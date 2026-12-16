{ pkgs, ... }:

# 外付けストレージ (HDD) のマウントと、それに依存するジャーナル永続化
{
  # 外付けストレージ: systemd.mounts を使って静的ユニットを nix ストアに生成する
  systemd.mounts = [
    {
      description = "External storage /mnt/disk";
      what = "/dev/sda1";
      where = "/mnt/disk";
      type = "ext4";
      options = "nofail,x-systemd.device-timeout=30,noatime";
      wantedBy = [ "local-fs.target" ];
    }
    {
      description = "External storage /mnt/2disk";
      what = "/dev/sda2";
      where = "/mnt/2disk";
      type = "ext4";
      options = "nofail,x-systemd.device-timeout=30,noatime";
      wantedBy = [ "local-fs.target" ];
    }
  ];

  # ジャーナルを HDD に永続保存 (14日間保持)
  systemd.services.journal-persist = {
    description = "Persist journal to HDD in real-time";
    after    = [ "mnt-disk.mount" "systemd-journald.service" ];
    requires = [ "mnt-disk.mount" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type       = "simple";
      User       = "root";
      Restart    = "on-failure";
      RestartSec = "5s";
      ExecStart  = pkgs.writeShellScript "journal-persist" ''
        mkdir -p /mnt/disk/journal
        LOG="/mnt/disk/journal/boot-$(date +%Y%m%d-%H%M%S).log"
        find /mnt/disk/journal -name "boot-*.log" -mtime +14 -delete 2>/dev/null || true
        exec ${pkgs.systemd}/bin/journalctl -b -f --no-tail --output=short-iso >> "$LOG"
      '';
    };
  };
}
