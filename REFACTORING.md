# raspi-nix リファクタリング / 速度改善メモ

作成日: 2026-12-16
対象: `flake.nix` / `flake.lock` / `configuration.nix` / `modules/` / `apps/hisaki` / `.gitignore`

> 作業開始時点で `configuration.nix` / `flake.nix` / `flake.lock` / `secrets/*.age` に
> 未コミット変更があった (cloudflared をトークン方式→credentials 方式へ、path input →
> GitHub input への切り替え)。これらはすべてそのまま残し、その上に変更を重ねている。
> コミット・push・実機への deploy は行っていない。

---

## 1. 現状

| 項目 | 内容 |
|---|---|
| ホスト | `nixosConfigurations.nixpi` (aarch64-linux, NixOS 24.11, nixpkgs `50ab793`) 1台 |
| デプロイ | deploy-rs, `remoteBuild = false` (x86_64 ホスト上でビルドして転送) |
| flake inputs | nixpkgs, deploy-rs, agenix, obsidian-vault-cli, discord-bridge, rust-overlay |
| lock ノード数 | **28** (nixpkgs が 4 種類、agenix が 2 個、ragenix/crane/home-manager/nix-darwin など) |
| 有効モジュール | obsidian-livesync, obsidian-github-push, daily-note-scheduler, hisaki (+ 未有効の obsidian-livesync-backup) |
| 未使用モジュール | `modules/cloudflared.nix`, `llama-server.nix`, `web-interface.nix`, `discord-claude.nix` (import されていない) |
| 自前ビルド | hisaki (Rust), discord_bridge (Rust, rust-overlay の stable), obsidian-vault (npm) |

## 2. 問題点 (調査結果)

### P1. `nixpkgs.buildPlatform = "x86_64-linux"` が実は効いていない (コメントと実態の不一致)
`nixpkgs.lib.nixosSystem { system = "aarch64-linux"; ... }` は legacy の `nixpkgs.system`
を設定する。この場合 `nixpkgs.hostPlatform` が未定義となり、`nixpkgs/nixos/modules/misc/nixpkgs.nix`
は `localSystem`/`crossSystem` 経路で pkgs を作るため **`buildPlatform` の指定は無視される**。

- 実際には全 derivation が `system = "aarch64-linux"` (ネイティブ aarch64)。
- キャッシュに無いもの (hisaki, discord_bridge, obsidian-vault など) は、ホストの
  binfmt_misc + QEMU で **エミュレーション実行**されてビルドされている
  (flake check 実行中、`qemu-aarch64 ... rustc` が多数動いているのを確認)。
- 「クロスビルド」と書かれたコメント・README・wizards の記述は不正確。
- ただし、本当にクロスにすると cache.nixos.org の aarch64 バイナリが一切使えず
  全パッケージをソースからビルドすることになるので、**現在の (意図せぬ) 構成の方が速い**。

### P2. cargo のビルド成果物 `apps/hisaki/target/` が git 管理されている (約 752MB / 2350 ファイル)
- flake のソースは「git 管理下のファイル」なので、これが丸ごと flake ソースに入る。
- さらに `modules/hisaki.nix` の `src = ../apps/hisaki` が `target/` ごと hisaki の入力になる。
  → **ローカルで `cargo build` するだけで hisaki の drv ハッシュが変わり、QEMU 上で再ビルド**
  (実測: `target/` 内の 1 ファイルを書き換えると toplevel drv が変わる。評価も 4.2s → 7.1s)。

### P3. flake inputs の推移的依存が多い
- `discord-bridge` はソースとしてしか使っていない (`discordBridgeSrc` → `buildRustPackage`)
  のに flake として扱っており、ragenix → agenix/crane/home-manager/nix-darwin/rust-overlay/
  flake-utils/nixpkgs ... と 18 個の推移的 input をロックしていた。
- `agenix` は `nixpkgs.follows` が無く、別ブランチ (nixos-26.05) の nixpkgs を取得していた。
  agenix の NixOS モジュールはシステム側の `pkgs` しか使わないので不要。
- `deploy-rs` も独自 nixpkgs を持つが、**これは意図的に残すべき** (deploy-rs.cachix.org の
  キャッシュに当てるため。follows するとデプロイ CLI/activate が手元ビルドになる)。

### P4. `nix flake check` がデプロイ元で実行できない system まで列挙していた
`checks = builtins.mapAttrs (...) deploy-rs.lib;` で darwin などの checks も生成され、
毎回 "omitted these incompatible systems" 警告が出ていた。
なお deployChecks の `activate` チェックは **システム toplevel 全体をビルドする**
(= flake check がコールドだと数十分かかるのはこのため)。

### P5. 構成・重複
- `configuration.nix` (212 行) にネットワーク・SSH・ストレージ・ジャーナル永続化・WiFi・
  cloudflared・nix 設定が全部入っている。
- `"rpi"` のハードコードがモジュールごとにばらばら (`hisaki`/`daily-note-scheduler` には
  `user` オプションがあるが `obsidian-livesync`/`obsidian-github-push` には無い)。
- `obsidian-github-push.nix` で `GIT_SSH_COMMAND` の組み立てがサービスと初期化ヘルパーで重複。
- `/mnt/2disk/obsidian-backup` が `obsidian-livesync.syncDir` / `obsidian-github-push.vaultDir` /
  `obsidian-livesync-backup.outputDir` の 3 か所で別々にデフォルト定義されている。
- `_module.args` で flake input を渡している (`specialArgs` が慣用的)。
- `modules/cloudflared.nix` (未使用) は Docker 時代の `docker-obsidian-livesync.service` に依存し、
  `configuration.nix` と同名の `age.secrets.cloudflared-creds` を定義している (import すると衝突)。

### P6. その他
- README / wizards が `nix run github:serokell/deploy-rs` (lock 外・毎回最新 rev 解決) を使用。
- `sd-image-aarch64.nix` をデプロイ用構成にも import しているため、`profiles/base.nix`
  (レスキュー用ツール群) なども実機に入る。
- `nixConfig` の `extra-substituters` に `cache.nixos.org` が重複指定 (害は無い)。
- nixpkgs は EOL の `nixos-24.11` 固定。

## 3. 提案と優先順位

| 優先 | 提案 | 効果 | リスク | 今回 |
|---|---|---|---|---|
| 高 | `apps/hisaki/target/` を git 管理から外し `.gitignore` に `target/` | flake ソース 752MB 削減、`cargo build` で再ビルドされなくなる | 無し (ファイルは残す) | **実施** |
| 高 | hisaki の `src` を `lib.fileset` で `Cargo.toml`/`Cargo.lock`/`src` に限定 | 無関係なファイル変更で QEMU 再ビルドしない | hisaki が 1 回だけ再ビルド (成果物は同一) | **実施** |
| 高 | `discord-bridge.flake = false` | lock から 18 ノード削除、不要な取得が消える | 無し (同じ rev/narHash) | **実施** |
| 高 | `agenix.inputs.nixpkgs.follows = "nixpkgs"` | nixpkgs (26.05) 1 本分の取得・ロックを削減 | 無し (drv 同一を確認) | **実施** |
| 中 | 効いていない `nixpkgs.buildPlatform` を削除し、実態をコメントで明記 | 誤解の解消 | 無し (drv 同一) | **実施** |
| 中 | `checks` を `x86_64-linux` のみに | 不要 system の列挙/警告を削除 | 無し | **実施** |
| 中 | `apps.x86_64-linux.deploy` (lock 固定の deploy-rs) と `packages.x86_64-linux.toplevel` を追加 | `nix run .#deploy -- .#nixpi` で rev 解決不要、実機に触れずに `nix build .#toplevel` | 無し | **実施** |
| 中 | `_module.args` → `specialArgs` | 慣用的、imports からも参照可能に | 無し (drv 同一) | **実施** |
| 中 | ストレージ/ジャーナル永続化を `modules/storage.nix` に分離 | configuration.nix の見通し改善 | 無し (drv 同一) | **実施** |
| 中 | `obsidian-livesync` / `obsidian-github-push` に `user` オプション、`vaultDir` を `syncDir` に連動、`GIT_SSH_COMMAND` 共通化 | 重複・ハードコード削減 | 無し (drv 同一) | **実施** |
| 中 | cloudflared 設定を `modules/` へ移し、旧 `modules/cloudflared.nix` を削除/置換 | 構成の統一、衝突する死にコード除去 | 未コミット変更と同じ箇所なので、それがコミットされてから | 未実施 |
| 中 | 未使用モジュール (`llama-server`, `web-interface`, `discord-claude`) の扱いを決める | 見通し改善 | 将来使う予定があるかはユーザー判断 | 未実施 |
| 中 | hisaki / discord_bridge だけを x86_64 上でクロスビルド (`pkgsCross.aarch64-multiplatform` 等) | QEMU ビルド (数分〜数十分) を大幅短縮 | クロス glibc 等が閉包に入り得る・検証コスト大 | 未実施 (要検討) |
| 低 | デプロイ構成から `sd-image-aarch64.nix` を外し、SD イメージ用だけに使う (`fileSystems`/extlinux は自前定義) | 閉包縮小 | **起動に直結**。実機検証が必要 | 未実施 |
| 低 | nixpkgs を 25.11 以降へ更新 | セキュリティ更新、Rust 1.85+ が標準で入り rust-overlay が不要になる可能性 | 大きな挙動変化 | 未実施 |
| 低 | README/wizards の `nix run github:serokell/deploy-rs` を `nix run .#deploy` に置換、「クロスビルド」表記の修正 | 一貫性 | 無し | README のみ一部実施 |

---

## 4. 実施した変更

すべて作業ツリー上の変更 (未コミット)。`git diff` / `git diff --cached` / `git status` で確認可能。

1. **`flake.nix`**
   - `agenix.inputs.nixpkgs.follows = "nixpkgs"` を追加。
   - `discord-bridge.flake = false` に変更 (不要になった `discord-bridge.inputs.nixpkgs.follows` を削除)。
   - deploy-rs を follows しない理由をコメントで明記。
   - 効いていなかった `nixpkgs.buildPlatform = "x86_64-linux"` を削除し、実際のビルド方式
     (aarch64 ネイティブ + binfmt/QEMU) をコメントで説明。
   - `_module.args.*` を `specialArgs` に移動 (名前は同じ: `obsidianVaultPkg`, `discordBridgeSrc`, `rustOverlay`)。
   - `packages.x86_64-linux.toplevel` と `apps.x86_64-linux.deploy` を追加。
   - `checks` を `checks.x86_64-linux = deploy-rs.lib.x86_64-linux.deployChecks self.deploy;` に変更。
2. **`flake.lock`**: 上記に合わせて再ロック。**他の input の rev は一切変えていない**
   (discord-bridge は `--override-input` で同じ rev `d4c26aa` に固定し、narHash も同一)。
   ノード数 28 → 14、nixpkgs 4 種 → 2 種 (システム用 24.11 + deploy-rs 用)。
3. **`.gitignore`**: `target/` を追加。
4. **`apps/hisaki/target/` を git の index から削除** (`git rm -r --cached`)。
   ローカルのファイルはそのまま残っている。この変更は staged 状態 (`git diff --cached` で確認)。
   元に戻す場合: `git restore --staged apps/hisaki/target`
5. **`modules/hisaki.nix`**: `src` を `lib.fileset.toSource` で `Cargo.toml` / `Cargo.lock` / `src/` に限定。
6. **`modules/storage.nix` (新規)**: `configuration.nix` から `systemd.mounts` (外付け HDD 2 本) と
   `journal-persist` サービスを移動。flake から見えるよう `git add -N` 済み。
7. **`configuration.nix`**: 上記ブロックを削除し `./modules/storage.nix` を import。
   (cloudflared 周りの既存の未コミット変更には手を触れていない)
8. **`modules/obsidian-livesync.nix`**: `user` オプション (既定 `"rpi"`) を追加し、
   `vault-env` の owner / `obsidian-vault-sync` の `User` / `chown` で使用。
9. **`modules/obsidian-github-push.nix`**: `user` オプション (既定 `"rpi"`) を追加、
   `vaultDir` の既定値を `config.services.obsidian-livesync.syncDir` に連動、
   `GIT_SSH_COMMAND` の組み立てを `let` に共通化 (生成スクリプトはバイト単位で同一)。
10. **`README.md`**: ビルド/検証/デプロイ用コマンド (`nix build .#toplevel`, `nix run .#deploy`) を追記、
    「クロスビルド」の表記を実態に合わせて修正。

## 5. 検証結果

環境: Nix 2.35.6, x86_64-linux 16 コア (aarch64 は binfmt/QEMU)。
before は作業開始時点の作業ツリー (ユーザーの未コミット変更込み) を scratchpad に複製して計測。
評価は `--option eval-cache false`。

### 5.1 生成されるシステムの同一性

| 比較 | 結果 |
|---|---|
| toplevel drv (before) | `y69s4xsi…-nixos-system-nixpi-24.11.20250630.50ab793.drv` |
| toplevel drv (after) | `2n48r5p2…-nixos-system-nixpi-24.11.20250630.50ab793.drv` |
| 閉包の drv 差分 | hisaki のソース (`hisaki` → `source`) と、その依存 4 つ (`hisaki.drv`, `unit-hisaki.service`, `system-units`, `etc`) **のみ**。それ以外 (specialArgs 化・agenix follows・storage 分割・モジュール整理・buildPlatform 削除) はすべて drv が完全一致 |
| `bin/hisaki` バイナリ | before/after とも sha256 `14c4f485…72b1` で **バイト一致** |
| `nix store diff-closures` | 差分なし (バージョン・サイズ変化なし) |
| `hisaki.service` の差分 | `ExecStart` のストアパスのみ |

→ 実機の挙動は変わらない (デプロイすると hisaki のストアパスが変わるので hisaki.service が 1 回再起動する)。

### 5.2 `nix flake check`

| | before | after |
|---|---|---|
| 結果 | all checks passed | all checks passed |
| コールド (初回ビルド込み) | 2309 s (hisaki + discord_bridge 等を QEMU でビルド) | 495 s (hisaki のみ QEMU で再ビルド) ※ |
| ウォーム (全てビルド済み) | 5.66 s | 5.89 s |
| incompatible systems 警告 | aarch64-darwin, aarch64-linux, x86_64-darwin | なし |

※ コールドの値は条件が揃っていない (before 側で discord_bridge のビルドが済んだ後に after を実行)
ので、速度改善の数値としては使わないこと。ウォームはほぼ同じ (誤差範囲)。

### 5.3 toplevel 評価時間 (`nix eval .#…toplevel.drvPath`, 3 回)

| | before | after |
|---|---|---|
| 通常時 | 4.20 / 4.15 / 4.17 s (≈785 MB) | 4.12 / 4.17 / 4.21 s (≈783 MB) |
| `apps/hisaki/target/` 内のファイルを 1 つ変更した直後 | **7.12 s、toplevel drv が変化 → hisaki を QEMU で再ビルドが必要** | **4.45 s、drv 変化なし (再ビルド不要)** |

通常時の評価時間は NixOS モジュール評価が支配的で変わらない。改善が効くのは
「ローカルで `cargo build` / `cargo check` した後」「初回クローン・フェッチ時」「lock 更新時」。

### 5.4 flake inputs

| | before | after |
|---|---|---|
| flake.lock ノード数 | 28 | 14 |
| nixpkgs の種類 | 4 | 2 |
| flake ソースに含まれる git 管理ファイル | 2422 (うち target/ 2350, 約 752MB) | 73 (新規 `modules/storage.nix` を含む) |

### 5.5 追加した出力の動作確認

- `nix run .#deploy -- --version` → `deploy-rs 1.0.0` (lock 固定版。初回は手元でビルドされた)
- `nix flake show` → `packages.x86_64-linux.{sdImage,toplevel}`, `apps.x86_64-linux.deploy`,
  `checks.x86_64-linux.{activate,deploy-schema}`, `nixosConfigurations.nixpi` が評価可能
- `packages.x86_64-linux.toplevel` の drv は `nixosConfigurations.nixpi…toplevel` と同一
- 実機への deploy / switch は行っていない

## 6. 残した課題

1. **cloudflared の整理**: 現在 `configuration.nix` に直書き。未コミット変更 (credentials 方式) が
   コミットされたら `modules/cloudflare-tunnel.nix` へ移し、使われていない旧
   `modules/cloudflared.nix` (Docker 前提・secret 名衝突) は削除するのがよい。
2. **未使用モジュール**: `llama-server.nix`, `web-interface.nix`, `discord-claude.nix`,
   `obsidian-livesync-backup.nix` (import 済みだが無効) を残すか削除するか決める。
3. **QEMU ビルドの高速化**: hisaki / discord_bridge は自前ビルドのためキャッシュに無く、毎回
   QEMU で数分〜十数分かかる。選択肢:
   - Rust パッケージだけ x86_64 上でクロスコンパイル (要検証: glibc の二重化など)
   - 自前のバイナリキャッシュ (cachix / attic) を用意し、ビルド済みを再利用
   - Pi のリモートビルダー化 (ただし SD/tmpfs 容量問題があるので外付け HDD に build-dir を置く現在の設定が前提)
4. **sd-image モジュールの分離**: デプロイ構成から `sd-image-aarch64.nix` を外す
   (`fileSystems."/"`, `boot.loader.generic-extlinux-compatible` 等を自前で定義)。起動に直結するため実機検証必須。
5. **nixpkgs の更新**: `nixos-24.11` は EOL。25.11 以降に上げれば Rust 1.85+ が標準で入り、
   discord_bridge のための rust-overlay が不要になる可能性がある。
6. **wizards の更新**: `wizards/*.sh` はまだ `nix run github:serokell/deploy-rs` を使っている。
   `nix run .#deploy` へ置き換えると lock と一致した deploy-rs が使われる。
   README のセットアップ手順にある `./setup.sh` も実際は `wizards/setup.sh`。
7. **`nixConfig` の整理**: `extra-substituters` の `cache.nixos.org` 重複、`cores`/`max-jobs`
   (信頼設定が必要で、ホスト側設定で十分) の扱い。
8. **`apps/web_interface` 系**: `node_modules` や `.svelte-kit` は git 管理外なので問題なし (確認済み)。

---

## 7. 追加作業: hisaki の完全削除 (2026-12-16, ユーザー指示)

hisaki (Discord イベントリレー) をサービス・ソース・依存ごと削除した。
これに伴い、上記 4〜5 章の hisaki に関する記述 (src の fileset 化、バイナリ一致の検証など) は過去の経緯となる。

### 削除したもの
- `modules/hisaki.nix` (`git rm`)
- `apps/hisaki/` (ソース `Cargo.toml` / `Cargo.lock` / `src/main.rs` を `git rm`、ローカルの `target/` 約 752MB も削除)
- `secrets/hisaki-env.age` (`git rm`。作業前から未コミット変更があったため、削除前の内容を
  `/tmp/claude-1000/s/114294273812/scratchpad/hisaki-env.age.bak` に退避。再起動等で消える一時領域)
- `secrets.nix` / `secrets/secrets.nix` の `hisaki-env.age` エントリ
- `configuration.nix`: `./modules/hisaki.nix` の import、`services.hisaki.enable`、
  cloudflared ingress の `hisaki-api.bido.dev → localhost:3001`
- `flake.nix` / `flake.lock`: hisaki 専用だった input `discord-bridge` と `rust-overlay`、および `specialArgs` の
  `discordBridgeSrc` / `rustOverlay` (lock ノード 14 → 11。他の input の rev は不変)

### 検証
- `nix flake check`: all checks passed (42 s)
- `nix build .#toplevel`: 成功 (`qkjxlpd6…-nixos-system-nixpi`)
- 直前の構成との `nix store diff-closures`:
  `discord.age`, `discord_bridge` (-4.7 MiB), `hisaki` (-3.2 MiB), `hisaki-env.age`, `unit-hisaki.service` が消えただけ
- `/etc/cloudflared/config.yml` の差分は `hisaki-api.bido.dev` の 2 行のみ
- age.secrets: `cloudflared-creds`, `couchdb-env`, `github-deploy-key`, `vault-env`, `wifi-env`

### 実機・外部に残るもの (要対応)
- 実機はまだ未デプロイ。`nix run .#deploy -- .#nixpi` で hisaki.service は停止・削除され、
  `/run/agenix` の hisaki-env / discord も消える。
- Cloudflare 側の `hisaki-api.bido.dev` DNS レコード (Tunnel の public hostname) は残っている。
  ingress から外したので 404 になるが、不要ならダッシュボードで削除する。
- `secrets/discord.age` (DISCORD_TOKEN) はどこからも参照されなくなったが、ファイルは残してある。
- 残課題「QEMU ビルドの高速化」は、自前 Rust ビルドが無くなったため対象は obsidian-vault (npm) のみになった。
- 残課題「nixpkgs 更新で rust-overlay 不要」は rust-overlay 自体を削除したので解消。
