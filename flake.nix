{
  description = "NixOS configuration for Raspberry Pi 4B";

  # プロジェクトレベルのキャッシュ設定
  nixConfig = {
    # バイナリキャッシュの設定
    extra-substituters = [
      "https://cache.nixos.org"
      "https://nix-community.cachix.org"
      "https://deploy-rs.cachix.org"
    ];

    extra-trusted-public-keys = [
      "cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY="
      "nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCYg3Fs="
      "deploy-rs.cachix.org-1:xfNobmiwF/vzvK1gpfediPwpdIP0rpDV2rYqx40zdSI="
    ];

    # ビルド最適化 (x86_64 ホストマシン用)
    max-jobs = "auto";  # 全CPUコアを使用
    cores = 4;          # 各ジョブで4コアまで使用 (メモリに応じて調整)
  };

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-24.11";

    # deploy-rs は意図的に nixpkgs を follows しない:
    # 自前の nixpkgs を使うことで deploy-rs.cachix.org のバイナリキャッシュに当たる。
    deploy-rs.url = "github:serokell/deploy-rs";

    # agenix の NixOS モジュールはシステム側の pkgs しか使わないため、
    # 独自 nixpkgs (別ブランチ) の取得・ロックは不要。
    agenix.url = "github:ryantm/agenix";
    agenix.inputs.nixpkgs.follows = "nixpkgs";

    obsidian-vault-cli.url = "github:K-REBO/obsidian-vault-cli";
    obsidian-vault-cli.inputs.nixpkgs.follows = "nixpkgs";
  };

  outputs = { self, nixpkgs, deploy-rs, agenix, obsidian-vault-cli }: {
    # 注意: `system = "aarch64-linux"` (legacy な nixpkgs.system) で指定しているため
    # nixpkgs.hostPlatform は未定義となり、nixpkgs.buildPlatform を設定しても無視される。
    # 実際には「aarch64 ネイティブビルド」になり、キャッシュに無いものは
    # ホストの binfmt (QEMU) で aarch64 としてビルドされる。
    # (cache.nixos.org の aarch64 バイナリが使えるので、これが最も速い)
    nixosConfigurations.nixpi = nixpkgs.lib.nixosSystem {
      system = "aarch64-linux";
      specialArgs = {
        obsidianVaultPkg = obsidian-vault-cli.packages.aarch64-linux.default;
      };
      modules = [
        "${nixpkgs}/nixos/modules/installer/sd-card/sd-image-aarch64.nix"
        ./configuration.nix
        agenix.nixosModules.default
      ];
    };

    # deploy-rs 設定
    deploy.nodes.nixpi = {
      hostname = "nixpi";
      profiles.system = {
        user = "root";
        sshUser = "rpi";
        path = deploy-rs.lib.aarch64-linux.activate.nixos self.nixosConfigurations.nixpi;

        # リモートビルドを無効化: x86_64 ホスト上で (キャッシュ + binfmt/QEMU で)
        # aarch64 としてビルドし、Pi の SD カード / 512M tmpfs を消費しない
        remoteBuild = false;

        # ターゲットが cache.nixos.org からダウンロード
        fastConnection = false;
      };
    };

    packages.x86_64-linux = {
      # SDイメージビルド用 (nix build .#sdImage)
      sdImage = self.nixosConfigurations.nixpi.config.system.build.sdImage;
      # 実機に触れずにシステムだけビルドする用 (nix build .#toplevel)
      toplevel = self.nixosConfigurations.nixpi.config.system.build.toplevel;
    };

    # lock で固定された deploy-rs CLI (nix run .#deploy -- .#nixpi)
    # `nix run github:serokell/deploy-rs` と違い、毎回の最新 rev 解決が不要。
    apps.x86_64-linux.deploy = deploy-rs.apps.x86_64-linux.default;

    # deploy-rs チェック (デプロイ元ホストの x86_64-linux のみ)
    # deploy-rs.lib は darwin 等も含むが、それらはこのホストでは実行できない。
    checks.x86_64-linux = deploy-rs.lib.x86_64-linux.deployChecks self.deploy;
  };
}
