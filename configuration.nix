{ config, pkgs, lib, ... }:

{
  imports = [
    ./modules/storage.nix
    ./modules/obsidian-livesync.nix
    ./modules/obsidian-livesync-backup.nix
    ./modules/obsidian-github-push.nix
    # ./modules/llama-server.nix
    # ./modules/web-interface.nix
    ./modules/daily-note-scheduler.nix
  ];

  networking.hostName = "nixpi";
  time.timeZone = "Asia/Tokyo";

  users.users.rpi = {
    isNormalUser = true;
    extraGroups = [ "wheel" "couchdb" ];
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHurSJOCksQe93WR+fEYP9MiyJXNcnrz58hG0mRZOMHM"
    ];
  };

  services.openssh = {
    enable = true;
    settings.PasswordAuthentication = false;
  };

  # sshdをOOMキラーから保護・自動再起動
  systemd.services.sshd.serviceConfig = {
    OOMScoreAdjust = -1000;
    Restart = "always";
    RestartSec = "5s";
  };
  systemd.services.sshd.unitConfig = {
    StartLimitIntervalSec = "120s";
    StartLimitBurst = 5;
  };

  security.sudo.wheelNeedsPassword = false;

  # Tailscale VPN
  services.tailscale = {
    enable = true;
    useRoutingFeatures = "both";
    extraUpFlags = [ "--ssh" ];
  };

  networking.firewall = {
    enable = true;
    allowedTCPPorts = [ 22 ];
    allowedUDPPorts = [ config.services.tailscale.port ];
    trustedInterfaces = [ "tailscale0" ];
  };

  # Obsidian LiveSync (native CouchDB)
  services.obsidian-livesync.enable = true;
  services.obsidian-livesync.dataDir = "/mnt/disk/couchdb";
  services.obsidian-livesync.dbName = "obsidian";

  # services.llama-server.enable = true;
  # services.web-interface.enable = true;

  # Obsidian デイリーノートスケジューラー
  services.daily-note-scheduler.enable = true;

  # Obsidian vault → GitHub push
  services.obsidian-github-push = {
    enable = true;
    remoteUrl = "git@github.com:K-REBO/obsidian-vault.git";
  };

  # WiFi
  age.secrets.wifi-env = {
    file = ./secrets/wifi-env.age;
  };
  networking.wireless = {
    enable = true;
    secretsFile = config.age.secrets.wifi-env.path;
    networks."JCOM_RDGN".pskRaw = "ext:PSK_JCOM_RDGN";
  };

  # Cloudflare Tunnel (tc.bido.dev)
  age.secrets.cloudflared-creds = {
    file = ./secrets/cloudflared-creds.age;
  };

  environment.etc."cloudflared/config.yml".text = ''
    tunnel: 83fe9e1d-86ce-4ae1-b870-73acdaf5645b
    credentials-file: ${config.age.secrets.cloudflared-creds.path}

    ingress:
      - hostname: obsidian.bido.dev
        service: http://localhost:5984
      - hostname: tc.bido.dev
        path: /reservation*
        service: http://localhost:5173
      - hostname: tc.bido.dev
        path: /studio-assignment*
        service: http://localhost:5174
      - hostname: tc.bido.dev
        service: http_status:404
      - service: http_status:404
  '';

  systemd.services.cloudflared = {
    description = "Cloudflare Tunnel";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    wantedBy = [ "multi-user.target" ];
    # /etc/cloudflared/config.yml (ingress 等) が変わったらデプロイ時に再起動する。
    # ユニット自体は変わらないため、これが無いと古い設定のまま動き続ける。
    restartTriggers = [ config.environment.etc."cloudflared/config.yml".source ];
    serviceConfig = {
      ExecStart = "${pkgs.cloudflared}/bin/cloudflared --config /etc/cloudflared/config.yml --metrics 127.0.0.1:8082 tunnel --no-autoupdate --protocol http2 run";
      Restart = "always";
      RestartSec = "10s";
    };
  };

  systemd.services.cloudflared-healthcheck = {
    description = "Cloudflare Tunnel connection health check";
    after = [ "cloudflared.service" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = let
        script = pkgs.writeShellScript "cloudflared-healthcheck" ''
          systemctl is-active --quiet cloudflared || exit 0
          CONNS=$(${pkgs.curl}/bin/curl -sf --max-time 3 http://127.0.0.1:8082/metrics 2>/dev/null \
            | ${pkgs.gnugrep}/bin/grep '^cloudflared_tunnel_ha_connections' \
            | ${pkgs.gawk}/bin/awk '{sum += $2} END {print sum+0}')
          if [ "''${CONNS:-0}" -eq 0 ]; then
            echo "cloudflared: no active tunnel connections, restarting"
            systemctl restart cloudflared
          fi
        '';
      in "${script}";
    };
  };

  systemd.timers.cloudflared-healthcheck = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "5min";
      OnUnitActiveSec = "5min";
    };
  };

  environment.systemPackages = with pkgs; [ bun git nodejs pnpm deno cloudflared ];

  programs.nix-ld.enable = true;

  nix.settings = {
    experimental-features = [ "nix-command" "flakes" ];
    trusted-users = [ "root" "rpi" ];
    # ビルド時の一時ディレクトリを SD カード上の /tmp (512M tmpfs) ではなく
    # 外付けディスクに置く (npm/cargo のビルドで容量不足になるため)
    build-dir = "/mnt/disk/nix-build-tmp";
  };

  systemd.tmpfiles.rules = [
    "d /mnt/disk/nix-build-tmp 0755 root root -"
  ];

  # gen28 に合わせて /tmp を tmpfs にマウント (512M)
  # これがないと切り替え時に tmp.mount を停止しようとして失敗する
  boot.tmp.useTmpfs = true;
  boot.tmp.tmpfsSize = "512M";

  system.stateVersion = "24.11";
}
