final: prev: {
  # Base build (FHS paths unmet at runtime; used as input to the -fhs package).
  proxmox-backup-server = final.callPackage ./pkgs/proxmox-backup-server/package.nix {
    # Releases where nettle is still 3.x have no separate nettle_3.
    nettle_3 = final.nettle_3 or final.nettle;
  };

  # Runnable PBS: the base package wrapped in an FHS environment.
  proxmox-backup-server-fhs = final.callPackage ./pkgs/proxmox-backup-server-fhs/package.nix { };
}
