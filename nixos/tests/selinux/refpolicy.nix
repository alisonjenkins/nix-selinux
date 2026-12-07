# The reference policy with the NixOS module: the system boots without
# denials, and logins and Nix builds work.
#
# With `enforcing = false` the same script runs in permissive mode and
# only prints the denials. That variant is a development tool: it shows
# everything a policy change breaks in one run.
#
# With `latestKernel = true` it runs on the newest kernel instead of the
# default one: kernels differ in what they ask the policy about.
{
  enforcing ? true,
  latestKernel ? false,
}:
{
  name =
    (if enforcing then "selinux-refpolicy" else "selinux-refpolicy-audit")
    + (if latestKernel then "-latest-kernel" else "");

  nodes.machine =
    { lib, pkgs, ... }:
    let
      demoScript = ''
        echo "context=$(tr -d '\0' < /proc/self/attr/current)"
        if cat /etc/hostname > /dev/null; then
          echo "hostname=readable"
        fi
        if cat /var/lib/demo-secret > /dev/null 2>&1; then
          echo "secret=readable"
        else
          echo "secret=denied"
        fi
      '';
      demo = pkgs.writeShellScript "demo" demoScript;
    in
    {
      imports = [
        ./ext4-nix.nix
      ];

      boot.kernelPackages = lib.mkIf latestKernel pkgs.linuxPackages_latest;

      security.selinux = {
        enable = true;
        mode = if enforcing then "enforcing" else "permissive";
        logAllDenials = !enforcing;
        confine.nixBuilds = true;

        # A service of this system's own: the module finds its program,
        # creates demo_t and starts the service in it.
        services.demo.rules = ''
          corecmd_exec_bin(demo_t)
          corecmd_exec_shell(demo_t)
          logging_send_syslog_msg(demo_t)
          allow demo_t self:fifo_file rw_fifo_file_perms;
        '';

        # The same service again, but only logging what it is denied.
        services.demo-learning = {
          permissive = true;
          rules = ''
            corecmd_exec_bin(demo_learning_t)
            corecmd_exec_shell(demo_learning_t)
            logging_send_syslog_msg(demo_learning_t)
            allow demo_learning_t self:fifo_file rw_fifo_file_perms;
          '';
        };
      };

      # Reads one file it is allowed to and one it is not, and reports.
      systemd.services.demo.serviceConfig = {
        Type = "oneshot";
        ExecStart = demo;
      };
      # A copy of the script, so that it is a different file.
      systemd.services.demo-learning.serviceConfig = {
        Type = "oneshot";
        ExecStart = pkgs.writeShellScript "demo-learning" demoScript;
      };

      # Test VMs cannot switch generations unless asked to.
      system.switch.enable = true;
      services.openssh.enable = true;
      # Test VMs switch time synchronisation off. Real machines run it.
      services.timesyncd.enable = lib.mkForce true;
      # A spare disk for an LVM volume group.
      virtualisation.emptyDiskImages = [ 256 ];
      environment.systemPackages = [
        pkgs.setools
        pkgs.sshpass
      ];
      users.users.alice = {
        isNormalUser = true;
        password = "foobar";
        extraGroups = [ "wheel" ];
      };
      virtualisation.memorySize = 2048;
    };

  testScript = ''
    strict = ${if enforcing then "True" else "False"}

    def denials():
        summary = machine.succeed(
            "journalctl -b --no-pager -o cat | grep 'avc:  denied'"
            " | sed -E 's/.*denied  (\\{[^}]*\\}).*comm=\"([^\"]*)\".*scontext=([^ ]+) tcontext=([^ ]+) tclass=([^ ]+).*/\\3 \\4 \\5 \\1 \\2/'"
            " | sort | uniq -c | sort -rn | head -150 || true"
        ).strip()
        print(summary)
        return summary if strict else ""

    def label(path):
        return machine.succeed(f"stat -c %C $(readlink -f {path})").strip()

    machine.start(allow_reboot=True)
    machine.wait_for_unit("multi-user.target")

    with subtest("the reference policy is loaded and enforcing"):
        assert machine.succeed("getenforce").strip() == ("Enforcing" if strict else "Permissive")
        status = machine.succeed("sestatus")
        print(status)
        assert "refpolicy" in status, status

    with subtest("PID 1 runs in the init domain"):
        pid1 = machine.succeed("cat /proc/1/attr/current").strip("\x00\n ")
        assert pid1 == "system_u:system_r:init_t:s0", pid1
        print(machine.succeed("ps -eo label,comm | sort | uniq -c | sort -rn"))

    with subtest("store content carries reference policy types"):
        assert label("/run/current-system/systemd/lib/systemd/systemd") == "system_u:object_r:init_exec_t:s0"
        assert label("/run/current-system/sw/bin/ls") == "system_u:object_r:bin_t:s0"
        assert label("/run/current-system/sw/bin/bash") == "system_u:object_r:shell_exec_t:s0"
        assert label("/etc/systemd/system/multi-user.target") == "system_u:object_r:systemd_unit_t:s0"

    with subtest("nothing failed during boot"):
        failed = machine.succeed("systemctl --failed --no-legend").strip()
        assert failed == "", failed

    with subtest("SSH login works"):
        machine.wait_for_unit("sshd.service")
        machine.succeed(
            "mkdir -p -m 700 /root/.ssh",
            "ssh-keygen -q -t ed25519 -N ''' -f /root/.ssh/id_ed25519",
            "cp /root/.ssh/id_ed25519.pub /root/.ssh/authorized_keys",
        )
        daemon = machine.succeed("ps -o label= -p $(systemctl show -P MainPID sshd.service)").strip()
        assert daemon == "system_u:system_r:sshd_t:s0", daemon
        session = machine.succeed(
            "ssh -n -o StrictHostKeyChecking=no -o BatchMode=yes root@localhost id -Z"
        ).strip()
        assert session == "unconfined_u:unconfined_r:unconfined_t:s0-s0:c0.c1023", session

    with subtest("SSH login with a password works"):
        session = machine.succeed(
            "sshpass -p foobar ssh -n -o StrictHostKeyChecking=no"
            " -o PreferredAuthentications=password -o PubkeyAuthentication=no"
            " alice@localhost id -Z"
        ).strip()
        assert session == "unconfined_u:unconfined_r:unconfined_t:s0-s0:c0.c1023", session
        machine.fail(
            "sshpass -p wrong ssh -n -o StrictHostKeyChecking=no"
            " -o PreferredAuthentications=password -o PubkeyAuthentication=no"
            " -o NumberOfPasswordPrompts=1 alice@localhost true"
        )

    with subtest("a user's service manager and message bus run in the user's domain"):
        machine.succeed("loginctl enable-linger alice")
        machine.wait_for_unit("user@1000.service")
        manager = machine.succeed("ps -o label= -p $(systemctl show -P MainPID user@1000.service)").strip()
        assert manager == "unconfined_u:unconfined_r:unconfined_t:s0-s0:c0.c1023", manager
        # What activating a new generation does for every logged-in user.
        machine.succeed(
            "sudo -u alice XDG_RUNTIME_DIR=/run/user/1000 systemctl --user daemon-reexec",
            "sudo -u alice XDG_RUNTIME_DIR=/run/user/1000 busctl --user list >&2",
            "sudo -u alice XDG_RUNTIME_DIR=/run/user/1000 systemctl --user is-system-running >&2",
        )
        print(machine.succeed("ps -eo label,user,args | grep -E 'dbus-broker|systemd --user' | grep -v grep"))
        # The same from the user's own login, as a deployment tool does.
        machine.succeed(
            "sshpass -p foobar ssh -n -o StrictHostKeyChecking=no"
            " -o PreferredAuthentications=password -o PubkeyAuthentication=no"
            " alice@localhost 'systemctl --user daemon-reexec && busctl --user list' >&2"
        )

    with subtest("the SSH session was registered with logind"):
        failures = machine.succeed("journalctl -b --no-pager | grep 'pam_systemd.*Failed' || true").strip()
        if strict:
            assert failures == "", failures

    with subtest("console login starts in the mapped context"):
        # In permissive mode the kernel prints every denial on the console,
        # which scrolls the login prompt away.
        if strict:
            machine.wait_until_tty_matches("1", "login: ")
            machine.send_chars("alice\n")
            machine.wait_until_tty_matches("1", "Password: ")
            machine.send_chars("foobar\n")
            machine.wait_until_succeeds("pgrep -u alice bash", timeout=60)
            machine.send_chars("id -Z > /tmp/console-context\n")
            machine.wait_for_file("/tmp/console-context")
            console = machine.succeed("cat /tmp/console-context").strip()
            assert console == "unconfined_u:unconfined_r:unconfined_t:s0-s0:c0.c1023", console

    with subtest("sudo and su work from the console session"):
        if strict:
            machine.send_chars("echo foobar | sudo -S id -u > /tmp/sudo-uid\n")
            machine.wait_until_succeeds("grep -qx 0 /tmp/sudo-uid", timeout=60)
            machine.send_chars("echo foobar | sudo -S id -Z > /tmp/sudo-context\n")
            machine.wait_until_succeeds("test -s /tmp/sudo-context", timeout=60)
            sudo = machine.succeed("cat /tmp/sudo-context").strip()
            assert sudo == "unconfined_u:unconfined_r:unconfined_t:s0-s0:c0.c1023", sudo
            machine.send_chars("sudo -n su -c 'id -u > /tmp/su-uid'\n")
            machine.wait_until_succeeds("grep -qx 0 /tmp/su-uid", timeout=60)

    with subtest("confined services run in their domains"):
        def domain(unit):
            return machine.succeed(
                f"ps -o label= -p $(systemctl show -P MainPID {unit})"
            ).strip().split(":")[2]

        for unit, expected in {
            "nscd.service": "nscd_t",
            "systemd-journald.service": "syslogd_t",
            "systemd-logind.service": "systemd_logind_t",
            "systemd-udevd.service": "udev_t",
            "dbus.service": "system_dbusd_t",
            "dhcpcd.service": "dhcpc_t",
        }.items():
            assert domain(unit) == expected, (unit, domain(unit))
        # The prompt on tty1 has become a login session by now.
        machine.succeed("systemctl start getty@tty2.service")
        gettys = machine.wait_until_succeeds("ps -C agetty -o label= | sort -u", timeout=30).strip()
        print(gettys)
        assert gettys == "system_u:system_r:getty_t:s0", gettys
        if strict:
            logins = machine.succeed("ps -C login -o label= | sort -u").strip()
            assert logins == "system_u:system_r:local_login_t:s0", logins
        # What confinement buys: unlike an unconfined service, sshd may
        # not read the shadow file or load a kernel module.
        for rule in [
            "-s sshd_t -t shadow_t -c file -p read",
            "-s sshd_t -c system -p module_load",
            "-s nscd_t -t shadow_t -c file -p read",
        ]:
            # Rules under a boolean that is off are listed with ":False".
            found = machine.succeed(f"sesearch -A {rule} | grep -v ':False$' || true").strip()
            assert found == "", found
        assert machine.succeed("sesearch -A -s initrc_t -t shadow_t -c file -p read").strip() != ""

    with subtest("a generic service can ping without privileges"):
        # What a monitoring probe in a container does: an ICMP socket
        # of the unprivileged kind, bound to an address.
        machine.succeed("sysctl -w net.ipv4.ping_group_range='0 2147483647'")
        machine.succeed(
            "systemd-run --wait --collect --service-type=exec"
            " -p CapabilityBoundingSet= -p NoNewPrivileges=yes"
            " /run/current-system/sw/bin/ping -c 1 -I 127.0.0.1 127.0.0.1"
        )
        for source in ["initrc_t", "unconfined_t"]:
            found = machine.succeed(f"sesearch -A -s {source} -c icmp_socket -p node_bind").strip()
            assert found != "", source

    with subtest("the Nix daemon runs in its domain and builds in the build domain"):
        machine.succeed("systemctl start nix-daemon.service")
        assert domain("nix-daemon.service") == "nix_daemon_t"
        # The builder reports its own context. Through the daemon, as
        # every user's builds go.
        machine.succeed(
            "NIX_REMOTE=daemon nix-build --no-substitute -E '"
            "derivation { name = \"selinux-test\"; system = builtins.currentSystem;"
            " builder = \"/bin/sh\"; args = [ \"-c\""
            " \"read -r context < /proc/self/attr/current; echo $context > $out\" ]; }'"
            " -o /tmp/result"
        )
        context = machine.succeed("tr -d '\\000' < /tmp/result").strip()
        print(context)
        if strict:
            assert context == "system_u:system_r:nix_build_t:s0", context
        # A build cannot read the password database, write the Nix
        # database or act on other processes.
        for query in [
            "-t shadow_t -c file -p read",
            "-t nix_var_t -c file -p write",
            "-t etc_t -c file -p write",
            "-t init_t -c process -p signal",
            "-t unconfined_t -c process -p ptrace",
        ]:
            rules = machine.succeed(f"sesearch -A -s nix_build_t {query} | grep -v ':False$' || true")
            assert "allow" not in rules, rules

    with subtest("activating a generation from a system service keeps logins working"):
        # nixos-rebuild runs the activation in a transient unit.
        # Its output goes wherever the caller's does: a pipe, a terminal,
        # a file.
        for ssh, sink in [("-n", ""), ("-tt", ""), ("-n", " > /tmp/switch.log 2>&1")]:
            machine.succeed(
                f"ssh {ssh} -o StrictHostKeyChecking=no -o BatchMode=yes root@localhost"
                " 'systemd-run --wait --collect --pipe --service-type=exec"
                f" /run/current-system/bin/switch-to-configuration test{sink}' >&2"
            )
        link = machine.succeed("stat -c %C /run/current-system").strip()
        assert link == "system_u:object_r:var_run_t:s0", link
        shadow = machine.succeed("stat -c %C /etc/shadow").strip()
        assert shadow == "system_u:object_r:shadow_t:s0", shadow
        machine.succeed(
            "sshpass -p foobar ssh -n -o StrictHostKeyChecking=no"
            " -o PreferredAuthentications=password -o PubkeyAuthentication=no"
            " alice@localhost true"
        )

    with subtest("udev notes a new LVM physical volume"):
        machine.wait_for_unit("systemd-timesyncd.service")
        disk = machine.succeed("lsblk -dnpo NAME,SIZE | awk '$2 == \"256M\" { print $1 }'").strip()
        machine.succeed(
            f"pvcreate {disk} >&2",
            f"vgcreate spare {disk} >&2",
            "lvcreate -L 64M -n data spare >&2",
            "mkfs.ext4 -q /dev/spare/data",
        )
        # Forget the volume group, and let udev find and activate it again.
        machine.succeed(
            "vgchange -an spare >&2",
            "rm -f /run/lvm/pvs_online/* /run/lvm/vgs_online/*",
            f"udevadm trigger --action=add {disk}",
            "udevadm settle",
        )
        machine.wait_until_succeeds("test -b /dev/spare/data", timeout=120)
        machine.succeed("mkdir -p /mnt && mount /dev/spare/data /mnt && umount /mnt")

    with subtest("the user of a service with DynamicUser can be looked up"):
        machine.succeed(
            "systemd-run --unit=dynamic-demo -p DynamicUser=yes -p User=dynamic-demo"
            " /run/current-system/sw/bin/sleep infinity"
        )
        # Through nscd, as every program on the system does.
        machine.wait_until_succeeds("getent passwd dynamic-demo")
        machine.succeed("systemctl stop dynamic-demo.service")

    with subtest("hostnamed starts and answers"):
        machine.succeed("hostnamectl status >&2")
        assert domain("systemd-hostnamed.service") == "systemd_hostnamed_t"

    with subtest("nothing was denied"):
        assert denials() == ""

    with subtest("a service confined by a local module is blocked from what its policy lacks"):
        machine.succeed("echo secret > /var/lib/demo-secret")
        machine.succeed("systemctl start demo.service")
        output = machine.succeed("journalctl -b -u demo.service --no-pager -o cat")
        print(output)
        print(machine.succeed("journalctl -b --no-pager | grep 'avc:  denied' | grep demo_t || true"))
        # The message bus enforces the policy too: the demo domain has no
        # rule to send messages to systemd.
        bus = machine.succeed(
            "sesearch -A -s demo_t -t init_t -c dbus -p send_msg | grep -v ':False$' || true"
        )
        assert "allow" not in bus, bus
        machine.succeed("ldd $(readlink -f /proc/$(pgrep -x -o dbus-broker)/exe) | grep libselinux")
        if strict:
            assert "context=system_u:system_r:demo_t:s0" in output, output
            assert "hostname=readable" in output, output
            assert "secret=denied" in output, output

    with subtest("a permissive service is logged, not blocked, while the system enforces"):
        machine.succeed("systemctl start demo-learning.service")
        output = machine.succeed("journalctl -b -u demo-learning.service --no-pager -o cat")
        print(output)
        if strict:
            assert "context=system_u:system_r:demo_learning_t:s0" in output, output
            assert "secret=readable" in output, output
            assert machine.succeed("getenforce").strip() == "Enforcing"

    with subtest("nixos-selinux reports status and turns denials into rules"):
        status = machine.succeed("nixos-selinux status")
        print(status)
        assert "refpolicy" in status, status
        assert "sshd_t" in status, status
        assert "WRONG" not in status, status
        listing = machine.succeed("nixos-selinux denials")
        print(listing)
        assert "demo_t" in listing, listing
        rules = machine.succeed("nixos-selinux denials --rules")
        print(rules)
        if strict:
            assert "allow demo_learning_t var_lib_t:" in rules, rules
        machine.succeed("nixos-selinux relabel >&2")
        machine.succeed("nixos-selinux help")
        machine.fail("nixos-selinux nonsense")

    with subtest("the system reboots cleanly into enforcing mode"):
        machine.reboot()
        machine.wait_for_unit("multi-user.target")
        assert machine.succeed("getenforce").strip() == ("Enforcing" if strict else "Permissive")
        failed = machine.succeed("systemctl --failed --no-legend").strip()
        assert failed == "", failed
        # The volume group is found and activated again, through udev.
        machine.wait_until_succeeds("test -b /dev/spare/data", timeout=120)
        machine.succeed("mkdir -p /mnt && mount /dev/spare/data /mnt && umount /mnt")
        assert denials() == ""
  '';
}
