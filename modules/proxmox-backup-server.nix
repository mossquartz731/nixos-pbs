{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.proxmox-backup-server;
  package = cfg.package;

  # When a custom cert is configured, install it at the paths PBS reads
  # (/etc/proxmox-backup/proxy.{pem,key}). proxmox-backup-api only generates a
  # self-signed cert when those are missing, so placing them before it starts
  # makes PBS use ours; leaving them unset falls back to the self-signed cert.
  tlsManaged = cfg.sslCertificate != null;
  installCert = pkgs.writeShellApplication {
    name = "proxmox-backup-install-cert";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      install -m 0640 -o proxmox-backup-server -g proxmox-backup-server \
        ${lib.escapeShellArg (toString cfg.sslCertificate)} /etc/proxmox-backup/proxy.pem
      install -m 0600 -o proxmox-backup-server -g proxmox-backup-server \
        ${lib.escapeShellArg (toString cfg.sslCertificateKey)} /etc/proxmox-backup/proxy.key
    '';
  };

  # Freeform escape hatch: any extra `--flag value` pairs PBS accepts that the
  # module does not expose as a first-class option. Keys are used verbatim as the
  # flag name (so use the kebab-case PBS spelling, e.g. `keep-daily`).
  settingsType = lib.types.attrsOf (
    lib.types.nullOr (
      lib.types.oneOf [
        lib.types.bool
        lib.types.int
        lib.types.str
      ]
    )
  );

  settingsOption = lib.mkOption {
    type = settingsType;
    default = { };
    example = {
      keep-daily = 7;
      keep-weekly = 4;
    };
    description = ''
      Extra options passed verbatim to `proxmox-backup-manager <res> create/update`
      as `--<key> <value>`. Use the kebab-case spelling PBS expects. A `null`
      value drops the flag; a boolean renders as `--<key> true|false`.
    '';
  };

  datastoreModule = lib.types.submodule {
    options = {
      path = lib.mkOption {
        type = lib.types.str;
        example = "/mnt/backup/main";
        description = ''
          Absolute filesystem path for the datastore's chunk store. The parent
          directory must already exist (e.g. mounted via `fileSystems`). The path
          is only applied at creation time; it cannot be changed afterward.
        '';
      };
      comment = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Optional description shown in the UI.";
      };
      gcSchedule = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "daily";
        description = "Garbage-collection schedule (systemd calendar event), e.g. `daily`.";
      };
      settings = settingsOption;
      requiresMount = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "/mnt/s3-cache";
        description = ''
          Mount point that must be mounted before this datastore is reconciled,
          so a missing disk never leaves the datastore on the root filesystem.
          The other declared resources are still reconciled.
        '';
      };
      createSettings = lib.mkOption {
        type = settingsType;
        default = { };
        example = {
          backend = "type=s3,client=offsite,bucket=my-pbs-bucket";
        };
        description = ''
          Options passed only when the datastore is created, for flags PBS
          refuses on update, such as `backend` or `reuse-datastore`.
        '';
      };
    };
  };

  # Secret values are read from files when the reconcile service runs, so they
  # never enter the Nix store. They are passed as command-line arguments, which
  # local users can see in the process list while the command runs.
  secretFileType = lib.types.str;

  s3EndpointModule = lib.types.submodule {
    options = {
      endpoint = lib.mkOption {
        type = lib.types.str;
        example = "{{bucket}}.s3.{{region}}.amazonaws.com";
        description = "S3 endpoint host; PBS expands `{{bucket}}` and `{{region}}`.";
      };
      region = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "eu-central-1";
        description = "Region to access the object store.";
      };
      accessKeyFile = lib.mkOption {
        type = secretFileType;
        example = "/run/secrets/pbs/s3-access-key";
        description = "File holding the S3 access key ID.";
      };
      secretKeyFile = lib.mkOption {
        type = secretFileType;
        example = "/run/secrets/pbs/s3-secret-key";
        description = "File holding the S3 secret key.";
      };
      settings = settingsOption;
    };
  };

  remoteModule = lib.types.submodule {
    options = {
      host = lib.mkOption {
        type = lib.types.str;
        example = "pbs2.example.com";
        description = "Remote host name or address.";
      };
      authId = lib.mkOption {
        type = lib.types.str;
        example = "sync@pbs!push";
        description = "User or API token ID used on the remote.";
      };
      passwordFile = lib.mkOption {
        type = lib.types.nullOr secretFileType;
        default = null;
        example = "/run/secrets/pbs/remote-token";
        description = ''
          File holding the password or API token secret. When `null`, an
          existing remote keeps its stored password and a missing remote fails
          the reconcile, since PBS cannot create one without it.
        '';
      };
      fingerprint = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "SHA-256 fingerprint of the remote's TLS certificate.";
      };
      comment = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Optional description shown in the UI.";
      };
      settings = settingsOption;
    };
  };

  jobModule = lib.types.submodule {
    options = {
      datastore = lib.mkOption {
        type = lib.types.str;
        description = "Datastore this job operates on (passed as `--store`).";
      };
      schedule = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "daily";
        description = "Run schedule (systemd calendar event).";
      };
      comment = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Optional description shown in the UI.";
      };
      disable = lib.mkOption {
        type = lib.types.nullOr lib.types.bool;
        default = null;
        description = "Whether the job is disabled.";
      };
      settings = settingsOption;
    };
  };

  # Render a {flag = value} set into shell-escaped `--flag value` array elements,
  # dropping nulls. Booleans become `--flag true|false`.
  renderArgs =
    flags:
    lib.concatStringsSep " " (
      lib.flatten (
        lib.mapAttrsToList (
          flag: val:
          if val == null then
            [ ]
          else if lib.isBool val then
            [
              "--${flag}"
              (lib.boolToString val)
            ]
          else
            [
              "--${flag}"
              (lib.escapeShellArg (toString val))
            ]
        ) flags
      )
    );

  # Ensure-and-update: create the resource if `show` fails, otherwise update it to
  # match. PBS `update` is idempotent, so re-running is a no-op when nothing drifted.
  #
  # `createOnlyFlags` are passed to `create` alone. `exists` overrides the `show`
  # check for resources without a `show` subcommand. `secrets` never reach a
  # command line: `create` gets a placeholder, then `set_secret` writes the value
  # from its file into the section, under PBS's own config lock.
  #
  # Each block runs in its own subshell, so one failing resource (an unreachable
  # S3 endpoint, a missing secret file) does not stop the others; the service
  # still fails at the end and names it.
  mkBlock =
    {
      kind,
      id,
      positional,
      flags,
      createOnlyFlags ? { },
      secrets ? [ ],
      requiresMount ? null,
      exists ? "proxmox-backup-manager ${kind} show ${lib.escapeShellArg id} >/dev/null 2>&1",
    }:
    let
      idArg = lib.escapeShellArg id;
      placeholders = lib.listToAttrs (map (s: lib.nameValuePair s.key "unset") secrets);
      setSecrets = lib.concatMapStrings (
        s:
        "set_secret ${lib.escapeShellArgs [
          s.config
          "${s.section}: ${id}"
          s.key
          s.file
          s.encoding
        ]}\n"
      ) secrets;
      mountCheck = lib.optionalString (requiresMount != null) ''
        if ! mountpoint -q ${lib.escapeShellArg requiresMount}; then
          echo "  ${requiresMount} is not mounted" >&2
          exit 1
        fi
      '';
    in
    ''
      set +e
      (
        set -e
        ${mountCheck}args=( ${renderArgs flags} )
        if ${exists}; then
          echo "  update ${kind} ${id}"
          proxmox-backup-manager ${kind} update ${idArg} "''${args[@]}"
        else
          echo "  create ${kind} ${id}"
          proxmox-backup-manager ${kind} create ${positional} "''${args[@]}" ${renderArgs (createOnlyFlags // placeholders)}
        fi
        ${setSecrets}
      )
      rc=$?
      set -e
      if [ "$rc" -ne 0 ]; then failed+=(${lib.escapeShellArg "${kind} ${id}"}); fi
    '';

  # Files and lock paths of the section configs that hold secrets.
  s3Config = {
    config = "/etc/proxmox-backup/s3.cfg";
    section = "s3-endpoint";
  };
  remoteConfig = {
    config = "/etc/proxmox-backup/remote.cfg";
    section = "remote";
  };

  s3EndpointBlocks = lib.mapAttrsToList (
    name: e:
    mkBlock {
      kind = "s3 endpoint";
      id = name;
      positional = lib.escapeShellArg name;
      exists = "proxmox-backup-manager s3 endpoint list --output-format json | jq -e --arg id ${lib.escapeShellArg name} 'any(.[]; .id == $id)' >/dev/null";
      flags = {
        endpoint = e.endpoint;
        region = e.region;
      }
      // e.settings;
      secrets = [
        (
          s3Config
          // {
            key = "access-key";
            file = e.accessKeyFile;
            encoding = "plain";
          }
        )
        (
          s3Config
          // {
            key = "secret-key";
            file = e.secretKeyFile;
            encoding = "plain";
          }
        )
      ];
    }
  ) cfg.ensureS3Endpoints;

  remoteBlocks = lib.mapAttrsToList (
    name: r:
    mkBlock {
      kind = "remote";
      id = name;
      positional = lib.escapeShellArg name;
      flags = {
        host = r.host;
        "auth-id" = r.authId;
        fingerprint = r.fingerprint;
        comment = r.comment;
      }
      // r.settings;
      # remote.cfg stores the password base64-encoded.
      secrets = lib.optional (r.passwordFile != null) (
        remoteConfig
        // {
          key = "password";
          file = r.passwordFile;
          encoding = "base64";
        }
      );
    }
  ) cfg.ensureRemotes;

  datastoreBlocks = lib.mapAttrsToList (
    name: d:
    mkBlock {
      kind = "datastore";
      id = name;
      positional = "${lib.escapeShellArg name} ${lib.escapeShellArg d.path}";
      flags = {
        comment = d.comment;
        "gc-schedule" = d.gcSchedule;
      }
      // d.settings;
      createOnlyFlags = d.createSettings;
      inherit (d) requiresMount;
    }
  ) cfg.ensureDatastores;

  mkJobBlocks =
    kind: jobs:
    lib.mapAttrsToList (
      name: j:
      mkBlock {
        inherit kind;
        id = name;
        positional = lib.escapeShellArg name;
        flags = {
          store = j.datastore;
          schedule = j.schedule;
          comment = j.comment;
          disable = j.disable;
        }
        // j.settings;
      }
    ) jobs;

  # `acl update` adds or replaces one entry, so re-running is a no-op.
  aclBlocks = map (
    a:
    ''
      echo "  acl ${a.path} ${a.role} ${a.authId}"
      if ! proxmox-backup-manager acl update ${lib.escapeShellArg a.path} ${lib.escapeShellArg a.role} --auth-id ${lib.escapeShellArg a.authId} --propagate ${lib.boolToString a.propagate}; then
        failed+=(${lib.escapeShellArg "acl ${a.path} ${a.authId}"})
      fi
    ''
  ) cfg.ensureAcl;

  # S3 endpoints and remotes first (datastores and sync jobs reference them),
  # then datastores, grants on them, then the job types.
  reconcileBlocks =
    s3EndpointBlocks
    ++ remoteBlocks
    ++ datastoreBlocks
    ++ aclBlocks
    ++ mkJobBlocks "prune-job" cfg.ensurePruneJobs
    ++ mkJobBlocks "verify-job" cfg.ensureVerifyJobs
    ++ mkJobBlocks "sync-job" cfg.ensureSyncJobs;

  hasDeclaredConfig = reconcileBlocks != [ ];

  reconcileScript = pkgs.writeShellApplication {
    name = "proxmox-backup-setup";
    runtimeInputs = [
      package
      pkgs.jq
      pkgs.gawk
      pkgs.coreutils
      pkgs.util-linux
    ];
    text = ''
      # The API daemon (proxmox-backup.service) sends sd_notify(READY) before this
      # oneshot runs, but give it a few retries in case it is still warming up.
      for ((i = 0; i < 30; i++)); do
        if proxmox-backup-manager datastore list >/dev/null 2>&1; then
          break
        fi
        sleep 1
      done

      # set_secret CONFIG SECTION KEY FILE ENCODING: replace KEY in SECTION with the
      # contents of FILE. The value travels through the environment to awk and the
      # file is rewritten in place, so it keeps PBS's owner and mode.
      set_secret() {
        local config=$1 section=$2 key=$3 file=$4 encoding=$5 value tmp lock fd
        value=$(< "$file")
        if [ "$encoding" = base64 ]; then
          value=$(printf '%s' "$value" | base64 -w0)
        fi
        lock="$(dirname "$config")/.$(basename "$config" .cfg).lck"
        tmp=$(mktemp)
        exec {fd}>>"$lock"
        flock "$fd"
        PBS_SECRET="$value" awk -v section="$section" -v key="$key" '
          /^[^ \t]/ { inside = ($0 == section) }
          inside && $1 == key { print "\t" key " " ENVIRON["PBS_SECRET"]; found = 1; next }
          { print }
          END { if (!found) exit 3 }
        ' "$config" > "$tmp"
        cat "$tmp" > "$config"
        exec {fd}>&-
        rm -f "$tmp"
      }

      failed=()
      ${lib.concatStringsSep "\n" reconcileBlocks}

      if [ "''${#failed[@]}" -ne 0 ]; then
        printf 'Not reconciled: %s\n' "''${failed[@]}" >&2
        exit 1
      fi
    '';
  };

  # Warn (don't fail) when a job points at a datastore the module doesn't manage:
  # it might be created in the GUI, so this is informational only.
  declaredStores = lib.attrNames cfg.ensureDatastores;
  jobStoreRefs =
    lib.mapAttrsToList (name: j: {
      inherit name;
      kind = "prune";
      store = j.datastore;
    }) cfg.ensurePruneJobs
    ++ lib.mapAttrsToList (name: j: {
      inherit name;
      kind = "verify";
      store = j.datastore;
    }) cfg.ensureVerifyJobs
    ++ lib.mapAttrsToList (name: j: {
      inherit name;
      kind = "sync";
      store = j.datastore;
    }) cfg.ensureSyncJobs;
  danglingJobs = lib.filter (r: !(lib.elem r.store declaredStores)) jobStoreRefs;
in
{
  options.services.proxmox-backup-server = {
    enable = lib.mkEnableOption "Proxmox Backup Server";

    package = lib.mkPackageOption pkgs "proxmox-backup-server-fhs" { };

    openFirewall = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Open TCP port 8007 for the Proxmox Backup web/API proxy.";
    };

    sslCertificate = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      example = "/run/secrets/pbs/cert.pem";
      description = ''
        Path to a PEM certificate (chain) to serve on the web/API port. When set
        (together with {option}`sslCertificateKey`) it is copied to
        `/etc/proxmox-backup/proxy.pem` before the daemons start. When `null`, PBS
        falls back to the self-signed certificate it generates on first start.
      '';
    };

    sslCertificateKey = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      example = "/run/secrets/pbs/key.pem";
      description = ''
        Path to the PEM private key matching {option}`sslCertificate`, copied to
        `/etc/proxmox-backup/proxy.key`. Reference a path managed by your secrets
        tooling (agenix/sops-nix); do not point at a file in the world-readable
        Nix store.
      '';
    };

    ensureDatastores = lib.mkOption {
      type = lib.types.attrsOf datastoreModule;
      default = { };
      example = lib.literalExpression ''
        {
          main = {
            path = "/mnt/backup/main";
            comment = "Primary store";
            gcSchedule = "daily";
          };
        }
      '';
      description = ''
        Datastores to reconcile on activation. Each entry is created (chunk store
        and config) if missing, otherwise updated to match. Datastores you create
        in the GUI but do not declare here are left untouched.
      '';
    };

    ensurePruneJobs = lib.mkOption {
      type = lib.types.attrsOf jobModule;
      default = { };
      example = lib.literalExpression ''
        {
          main-prune = {
            datastore = "main";
            schedule = "daily";
            settings = { keep-daily = 7; keep-weekly = 4; };
          };
        }
      '';
      description = "Prune jobs to reconcile on activation (`proxmox-backup-manager prune-job`).";
    };

    ensureVerifyJobs = lib.mkOption {
      type = lib.types.attrsOf jobModule;
      default = { };
      example = lib.literalExpression ''
        {
          main-verify = {
            datastore = "main";
            schedule = "sun 02:00";
          };
        }
      '';
      description = "Verification jobs to reconcile on activation (`proxmox-backup-manager verify-job`).";
    };

    ensureSyncJobs = lib.mkOption {
      type = lib.types.attrsOf jobModule;
      default = { };
      example = lib.literalExpression ''
        {
          main-sync = {
            datastore = "main";
            schedule = "03:00";
            settings = { remote = "site-b"; remote-store = "main"; };
          };
        }
      '';
      description = ''
        Sync jobs to reconcile on activation (`proxmox-backup-manager sync-job`).
        Set the remote via `settings.remote` / `settings."remote-store"`; declare
        it in {option}`ensureRemotes` or create it outside this module.
      '';
    };

    ensureS3Endpoints = lib.mkOption {
      type = lib.types.attrsOf s3EndpointModule;
      default = { };
      example = lib.literalExpression ''
        {
          offsite = {
            endpoint = "{{bucket}}.s3.{{region}}.amazonaws.com";
            region = "eu-central-1";
            accessKeyFile = "/run/secrets/pbs/s3-access-key";
            secretKeyFile = "/run/secrets/pbs/s3-secret-key";
          };
        }
      '';
      description = ''
        S3 endpoints to reconcile on activation (`proxmox-backup-manager s3
        endpoint`). Reference one from a datastore with
        `createSettings.backend = "type=s3,client=<id>,bucket=<bucket>"`.
      '';
    };

    ensureRemotes = lib.mkOption {
      type = lib.types.attrsOf remoteModule;
      default = { };
      example = lib.literalExpression ''
        {
          site-b = {
            host = "pbs2.example.com";
            authId = "sync@pbs!push";
            passwordFile = "/run/secrets/pbs/site-b-token";
            fingerprint = "64:d3:...:9f";
          };
        }
      '';
      description = "Remotes to reconcile on activation (`proxmox-backup-manager remote`).";
    };

    ensureAcl = lib.mkOption {
      type = lib.types.listOf (
        lib.types.submodule {
          options = {
            path = lib.mkOption {
              type = lib.types.str;
              example = "/datastore/main";
              description = "ACL path.";
            };
            role = lib.mkOption {
              type = lib.types.str;
              example = "DatastoreBackup";
              description = "Role granted on the path.";
            };
            authId = lib.mkOption {
              type = lib.types.str;
              example = "sync@pbs!push";
              description = "User or API token receiving the role.";
            };
            propagate = lib.mkOption {
              type = lib.types.bool;
              default = true;
              description = "Whether the grant applies below the path.";
            };
          };
        }
      );
      default = [ ];
      description = ''
        Grants to add on activation (`proxmox-backup-manager acl update`). Grants
        that are not declared are left in place. The user or token must exist.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    users.groups.proxmox-backup-server = { };
    users.users.proxmox-backup-server = {
      isSystemUser = true;
      group = "proxmox-backup-server";
      extraGroups = [ "tape" ];
      home = "/var/lib/proxmox-backup";
      createHome = true;
    };

    environment.systemPackages = [ package ];

    security.pam.services.proxmox-backup-auth = { };

    networking.firewall.allowedTCPPorts = lib.mkIf cfg.openFirewall [ 8007 ];

    systemd.tmpfiles.rules = [
      "d /etc/proxmox-backup 0700 proxmox-backup-server proxmox-backup-server - -"
      "d /var/lib/proxmox-backup 0750 proxmox-backup-server proxmox-backup-server - -"
      "d /var/log/proxmox-backup 0750 proxmox-backup-server proxmox-backup-server - -"
      "d /var/log/proxmox-backup/api 0750 proxmox-backup-server proxmox-backup-server - -"
      "d /var/cache/proxmox-backup 0750 proxmox-backup-server proxmox-backup-server - -"
      "d /run/proxmox-backup 0750 proxmox-backup-server proxmox-backup-server - -"
    ];

    systemd.services.proxmox-backup = {
      description = "Proxmox Backup API Server";
      wantedBy = [ "multi-user.target" ];
      after = [ "network.target" ];
      # Re-copy + restart (so PBS re-reads the cert) when the source files change.
      restartTriggers = lib.mkIf tlsManaged [
        cfg.sslCertificate
        cfg.sslCertificateKey
      ];
      serviceConfig = {
        Type = "notify";
        # The daemon is FHS-wrapped (bwrap) by the package, so the process that
        # sends sd_notify(READY=1) is a child of the ExecStart process; allow it.
        NotifyAccess = "all";
        # Copy the custom cert into place (as root, before the daemon starts) so
        # proxmox-backup-api uses it instead of generating a self-signed one.
        ExecStartPre = lib.mkIf tlsManaged (lib.getExe installCert);
        ExecStart = "${package}/libexec/proxmox-backup/proxmox-backup-api";
        ExecReload = "${pkgs.coreutils}/bin/kill -HUP $MAINPID";
        PIDFile = "/run/proxmox-backup/api.pid";
        Restart = "on-failure";
      };
    };

    systemd.services.proxmox-backup-proxy = {
      description = "Proxmox Backup API Proxy Server";
      wantedBy = [ "multi-user.target" ];
      after = [
        "network.target"
        "proxmox-backup.service"
      ];
      requires = [ "proxmox-backup.service" ];
      # proxmox-backup.service copies the cert in its ExecStartPre and is ordered
      # first; restart the proxy too so it re-reads a renewed cert.
      restartTriggers = lib.mkIf tlsManaged [
        cfg.sslCertificate
        cfg.sslCertificateKey
      ];
      serviceConfig = {
        Type = "notify";
        NotifyAccess = "all";
        ExecStart = "${package}/libexec/proxmox-backup/proxmox-backup-proxy";
        ExecReload = "${pkgs.coreutils}/bin/kill -HUP $MAINPID";
        PIDFile = "/run/proxmox-backup/proxy.pid";
        Restart = "on-failure";
        User = "proxmox-backup-server";
        Group = "proxmox-backup-server";
      };
    };

    systemd.services.proxmox-backup-daily-update = {
      description = "Proxmox Backup daily update jobs";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${package}/libexec/proxmox-backup/proxmox-daily-update";
      };
    };

    systemd.timers.proxmox-backup-daily-update = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "*-*-* 02:15:00";
        RandomizedDelaySec = "1h";
        Persistent = true;
      };
    };

    # Reconcile declared datastores and prune/verify/sync jobs once the API daemon
    # is up. Runs as root: proxmox-backup-manager connects to the local API daemon
    # using the privileged auth key in /etc/proxmox-backup.
    systemd.services.proxmox-backup-setup = lib.mkIf hasDeclaredConfig {
      description = "Reconcile declarative Proxmox Backup config";
      wantedBy = [ "multi-user.target" ];
      after = [ "proxmox-backup.service" ];
      requires = [ "proxmox-backup.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = lib.getExe reconcileScript;
      };
    };

    assertions = [
      {
        assertion = (cfg.sslCertificate == null) == (cfg.sslCertificateKey == null);
        message = "services.proxmox-backup-server: set both sslCertificate and sslCertificateKey, or neither.";
      }
    ];

    warnings = map (
      r:
      "services.proxmox-backup-server: ${r.kind} job '${r.name}' references datastore "
      + "'${r.store}', which is not declared in services.proxmox-backup-server.ensureDatastores; "
      + "assuming it is managed externally."
    ) danglingJobs;
  };
}
