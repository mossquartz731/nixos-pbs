# End-to-end NixOS VM test for the proxmox-backup-server module.
#
# Boots a PBS server built from this repo with every module feature enabled
# (declarative datastore + prune/verify jobs, custom TLS cert) and drives a real
# backup -> restore -> verify -> garbage-collect cycle with proxmox-backup-client.
#
# Run with: nix build .#checks.<system>.integration
{
  self,
  pkgs,
}:

let
  rootPassword = "test-password";

  # Throwaway TLS cert/key for exercising services.proxmox-backup-server.ssl*.
  # A store path is fine here: this key is generated per build and never secret.
  testCert =
    pkgs.runCommand "pbs-test-cert"
      {
        nativeBuildInputs = [ pkgs.openssl ];
      }
      ''
        mkdir -p $out
        openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
          -keyout $out/key.pem -out $out/cert.pem -subj "/CN=pbs-test.local"
      '';
in
pkgs.testers.runNixOSTest {
  name = "proxmox-backup-server";

  node.pkgsReadOnly = false;

  nodes.machine = {
    imports = [ self.nixosModules.proxmox-backup-server ];

    nixpkgs.overlays = [ self.overlays.default ];

    # Headroom for the FHS-wrapped daemons + a backup workload. Multiple vCPUs
    # speed up boot/service startup (and matters most under the slow TCG
    # emulation used when the runner has no KVM).
    virtualisation.memorySize = 2048;
    virtualisation.cores = 4;
    virtualisation.diskSize = 4096;

    # The test framework sets an empty root hashedPasswordFile (mkOverride 150),
    # which would win over `password` and break root@pam auth. Clear it so our
    # password is the effective one.
    users.users.root.hashedPasswordFile = pkgs.lib.mkForce null;
    users.users.root.password = rootPassword;

    environment.systemPackages = [
      pkgs.proxmox-backup-client
      pkgs.openssl
      pkgs.jq
    ];

    services.proxmox-backup-server = {
      enable = true;
      openFirewall = true;

      sslCertificate = "${testCert}/cert.pem";
      sslCertificateKey = "${testCert}/key.pem";

      ensureDatastores.main = {
        path = "/var/lib/proxmox-backup/datastores/main";
        comment = "Test store";
        gcSchedule = "daily";
      };
      ensurePruneJobs.main-prune = {
        datastore = "main";
        schedule = "daily";
        settings = {
          keep-daily = 7;
          keep-weekly = 4;
        };
      };
      ensureVerifyJobs.main-verify = {
        datastore = "main";
        schedule = "sun 02:00";
      };
      ensureS3Endpoints.offsite = {
        endpoint = "{{bucket}}.s3.{{region}}.example.invalid";
        region = "test-1";
        accessKeyFile = "/etc/pbs-test/s3-access-key";
        secretKeyFile = "/etc/pbs-test/s3-secret-key";
        settings.path-style = true;
      };
      ensureRemotes.self = {
        host = "localhost";
        authId = "root@pam";
        passwordFile = "/etc/pbs-test/root-password";
        comment = "Loopback remote";
      };
      ensureDatastores.copy = {
        path = "/var/lib/proxmox-backup/datastores/copy";
        createSettings.comment = "Set only at creation";
      };
      # Its disk is never mounted: the reconcile must skip it and still do the rest.
      ensureDatastores.unmounted = {
        path = "/mnt/absent/unmounted";
        requiresMount = "/mnt/absent";
      };
      ensureAcl = [
        {
          path = "/datastore/copy";
          role = "DatastoreAudit";
          authId = "audit@pbs";
        }
      ];
      ensureSyncJobs.main-push = {
        datastore = "main";
        schedule = "hourly";
        settings = {
          remote = "self";
          remote-store = "copy";
          sync-direction = "push";
        };
      };
    };

    # Test-only values; a real deployment points these at its secrets tooling.
    environment.etc."pbs-test/s3-access-key".text = "test-access-key";
    environment.etc."pbs-test/s3-secret-key".text = "test-secret-key";
    environment.etc."pbs-test/root-password".text = rootPassword;

    # The module grants roles but does not create users; make the grant's user first.
    systemd.services.proxmox-backup-setup.preStart =
      "PATH=/run/current-system/sw/bin; proxmox-backup-manager user list | grep -q audit@pbs || proxmox-backup-manager user create audit@pbs";
  };

  testScript = ''
    root_password = "${rootPassword}"

    machine.start()

    # Daemons up and declarative reconcile finished (oneshot + RemainAfterExit).
    machine.wait_for_unit("proxmox-backup.service")
    machine.wait_for_unit("proxmox-backup-proxy.service")
    # The unmounted datastore makes the reconcile fail after doing everything else.
    machine.wait_until_succeeds("systemctl show -P ActiveState proxmox-backup-setup.service | grep -qx failed")
    machine.wait_for_open_port(8007)

    with subtest("a resource that cannot be reconciled does not stop the others"):
        machine.succeed("journalctl -u proxmox-backup-setup.service | grep -q 'Not reconciled: datastore unmounted'")
        machine.fail("proxmox-backup-manager datastore show unmounted")
        machine.fail("test -e /mnt/absent/unmounted")

    with subtest("declarative datastore was created"):
        machine.succeed("proxmox-backup-manager datastore list | grep -w main")
        machine.succeed("test -d /var/lib/proxmox-backup/datastores/main/.chunks")

    with subtest("declarative jobs were created"):
        machine.succeed("proxmox-backup-manager prune-job list | grep -w main-prune")
        machine.succeed("proxmox-backup-manager verify-job list | grep -w main-verify")

    with subtest("declarative S3 endpoint and remote were created"):
        import base64, json
        endpoints = json.loads(machine.succeed(
            "proxmox-backup-manager s3 endpoint list --output-format json"
        ))
        offsite = next(e for e in endpoints if e["id"] == "offsite")
        assert offsite["region"] == "test-1", offsite
        assert offsite["access-key"] == "test-access-key", offsite
        remote = json.loads(machine.succeed(
            "proxmox-backup-manager remote show self --output-format json"
        ))
        assert remote["auth-id"] == "root@pam", remote
        # `sync-job list` shows pull jobs unless asked for the other direction.
        machine.succeed("proxmox-backup-manager sync-job list --sync-direction push | grep -w main-push")
        copy = json.loads(machine.succeed(
            "proxmox-backup-manager datastore show copy --output-format json"
        ))
        assert copy.get("comment") == "Set only at creation", copy
        acl = json.loads(machine.succeed("proxmox-backup-manager acl list --output-format json"))
        assert any(
            a["path"] == "/datastore/copy" and a["roleid"] == "DatastoreAudit" and a["ugid"] == "audit@pbs"
            for a in acl
        ), acl
        # Secret values are read from files at run time, never stored in the script.
        machine.fail("grep -rq test-secret-key /nix/store/*-proxmox-backup-setup/")
        # They reach PBS's config without a command line: no reconcile process ever had them as arguments.
        machine.succeed("grep -qxP '\\tsecret-key test-secret-key' /etc/proxmox-backup/s3.cfg")
        machine.succeed(f"grep -qxP '\\tpassword {base64.b64encode(root_password.encode()).decode()}' /etc/proxmox-backup/remote.cfg")
        machine.fail("journalctl -b -o verbose | grep -q -e test-secret-key -e test-password")

    with subtest("a second reconcile updates in place"):
        machine.fail("systemctl restart proxmox-backup-setup.service")
        machine.succeed("proxmox-backup-manager remote show self")
        copy = json.loads(machine.succeed(
            "proxmox-backup-manager datastore show copy --output-format json"
        ))
        assert copy.get("comment") == "Set only at creation", copy

    with subtest("custom TLS certificate is served"):
        subject = machine.succeed(
            "echo | openssl s_client -connect localhost:8007 2>/dev/null "
            "| openssl x509 -noout -subject"
        )
        assert "pbs-test.local" in subject, f"unexpected cert subject: {subject!r}"

    with subtest("backup, restore, verify and GC round-trip"):
        machine.succeed("mkdir -p /root/data")
        machine.succeed("echo hello-pbs > /root/data/hello.txt")

        # The client pins the served cert by fingerprint; take PBS's own
        # canonical value so the format matches exactly.
        fp = machine.succeed(
            "proxmox-backup-manager cert info | sed -n 's/.*Fingerprint (sha256): //p'"
        ).strip()

        env = (
            f"PBS_PASSWORD={root_password!r} "
            f"PBS_FINGERPRINT={fp!r} "
            "PBS_REPOSITORY=root@pam@localhost:main"
        )

        machine.succeed(f"cd /root && {env} proxmox-backup-client backup data.pxar:/root/data")

        snapshots = machine.succeed(
            f"{env} proxmox-backup-client snapshot list --output-format json"
        )
        import json, datetime
        snap = json.loads(snapshots)[0]
        # JSON gives backup-time as an epoch int, but the restore CLI parses the
        # snapshot time as RFC3339 (UTC, 'Z'), so convert it.
        ts = datetime.datetime.fromtimestamp(
            snap["backup-time"], datetime.timezone.utc
        ).strftime("%Y-%m-%dT%H:%M:%SZ")
        snapshot = f"{snap['backup-type']}/{snap['backup-id']}/{ts}"

        machine.succeed(
            f"{env} proxmox-backup-client restore {snapshot} data.pxar /root/restore"
        )
        machine.succeed("grep -q hello-pbs /root/restore/hello.txt")

        # Server-side workloads against the populated datastore.
        machine.succeed("proxmox-backup-manager verify main")
        machine.succeed("proxmox-backup-manager garbage-collection start main")

    with subtest("daily update finishes without an apt task"):
        # Upstream's daily update also refreshes the apt database, which has no
        # apt-get to run here and would leave a failed aptupdate task behind.
        machine.succeed("systemctl start proxmox-backup-daily-update.service")
        tasks = json.loads(machine.succeed(
            "proxmox-backup-manager task list --all --limit 1000 --output-format json"
        ))
        apt_tasks = [t["upid"] for t in tasks if t["worker_type"] == "aptupdate"]
        assert not apt_tasks, f"daily update started apt tasks: {apt_tasks}"
  '';
}
