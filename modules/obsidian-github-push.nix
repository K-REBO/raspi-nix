{ config, pkgs, lib, ... }:

let
  cfg = config.services.obsidian-github-push;
  git = "${pkgs.git}/bin/git";
  ssh = "${pkgs.openssh}/bin/ssh";

  sshKeyPath = config.age.secrets.github-deploy-key.path;
in
{
  options.services.obsidian-github-push = {
    enable = lib.mkEnableOption "Obsidian vault を GitHub にプッシュするサービス";

    vaultDir = lib.mkOption {
      type = lib.types.path;
      # obsidian-vault-sync (modules/obsidian-livesync.nix) の出力先と揃える
      default = config.services.obsidian-livesync.syncDir;
      defaultText = lib.literalExpression "config.services.obsidian-livesync.syncDir";
      description = "obsidian-vault-sync の出力ディレクトリ";
    };

    gitDir = lib.mkOption {
      type = lib.types.path;
      # vaultDir の中に .git を置くと obsidian-vault sync --delete に中身を消されるため外に置く
      default = "${toString cfg.vaultDir}.git";
      defaultText = lib.literalExpression ''"''${vaultDir}.git"'';
      description = "git データの保存先 (vaultDir の外であること)";
    };

    user = lib.mkOption {
      type = lib.types.str;
      default = "rpi";
      description = "push を実行するユーザー (deploy key の所有者)";
    };

    remoteUrl = lib.mkOption {
      type = lib.types.str;
      example = "git@github.com:user/obsidian-vault.git";
      description = "GitHub リモート URL (SSH 形式)";
    };

    branch = lib.mkOption {
      type = lib.types.str;
      default = "main";
      description = "プッシュ先ブランチ名";
    };

    gitUserName = lib.mkOption {
      type = lib.types.str;
      default = "Bido Nakamura";
    };

    gitUserEmail = lib.mkOption {
      type = lib.types.str;
      default = "58938944+K-REBO@users.noreply.github.com";
    };
  };

  config = lib.mkIf cfg.enable {
    age.secrets.github-deploy-key = {
      file = ../secrets/github-deploy-key.age;
      mode = "0400";
      owner = cfg.user;
    };

    # obsidian-vault-sync 完了後に github-push を起動
    systemd.services.obsidian-vault-sync = {
      wants = [ "obsidian-github-push.service" ];
    };

    systemd.services.obsidian-github-push = {
      description = "Obsidian vault GitHub push";
      after = [ "obsidian-vault-sync.service" "network-online.target" ];
      wants = [ "network-online.target" ];
      serviceConfig = {
        Type = "oneshot";
        User = cfg.user;
        # gitDir の親は root 所有のことがあるので root で作成する
        ExecStartPre = "+${pkgs.coreutils}/bin/install -d -m 0700 -o ${cfg.user} ${cfg.gitDir}";
        ExecStart = pkgs.writeShellScript "obsidian-github-push" ''
          set -euo pipefail

          export GIT_DIR="${cfg.gitDir}"
          export GIT_WORK_TREE="${cfg.vaultDir}"
          export GIT_SSH_COMMAND="${ssh} -i ${sshKeyPath} -o StrictHostKeyChecking=accept-new -o BatchMode=yes"
          BRANCH="${cfg.branch}"

          if [ ! -f "$GIT_DIR/HEAD" ]; then
            echo "git リポジトリを初期化: $GIT_DIR"
            ${git} init -b "$BRANCH"
          fi
          ${git} config remote.origin.url "${cfg.remoteUrl}"
          ${git} config remote.origin.fetch "+refs/heads/*:refs/remotes/origin/*"
          ${git} config user.name "${cfg.gitUserName}"
          ${git} config user.email "${cfg.gitUserEmail}"

          # ローカルに履歴が無ければリモートの履歴を引き継ぐ (作業ツリーは変更しない)
          if ! ${git} rev-parse -q --verify HEAD >/dev/null; then
            ${git} fetch origin
            if ${git} rev-parse -q --verify "refs/remotes/origin/$BRANCH" >/dev/null; then
              ${git} reset -q --mixed "refs/remotes/origin/$BRANCH"
            fi
          fi

          cd "$GIT_WORK_TREE"
          ${git} add -A
          if ${git} diff --cached --quiet; then
            echo "変更なし"
          else
            ${git} commit -q -m "vault backup: $(date "+%Y-%m-%d %H:%M:%S")"
          fi

          # 前回コミット後に push だけ失敗した分も送れるよう、常に push する
          ${git} push origin HEAD:"$BRANCH"
          echo "プッシュ完了"
        '';
        Restart    = "on-failure";
        RestartSec = "60s";
        StandardOutput = "journal";
        StandardError = "journal";
      };
      unitConfig = {
        # HDD 未マウント時に空の vault を push しない
        RequiresMountsFor = [ cfg.vaultDir cfg.gitDir ];
        StartLimitBurst       = 3;
        StartLimitIntervalSec = "600s";
      };
    };
  };
}
