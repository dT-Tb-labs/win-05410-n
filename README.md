# win-05410-n

**Keep a Windows laptop awake with the lid closed — only while Caps Lock is ON — black out all monitors on lid close, and physically power the monitors off after a few minutes of no input.**

A single-file [AutoHotkey v2](https://www.autohotkey.com/) tray tool. UI messages are in English.

*Also known as / useful if you're searching for: **clamshell mode for Windows**, run a laptop with the **lid closed / lid shut**, **keep laptop awake / prevent sleep on lid close**, **external-monitor-only** setup, disable "lid close = sleep", keep builds/downloads/SSH/Claude Code running with the lid down — without editing your power plan by hand.*

> 日本語の説明は [下の「日本語」セクション](#日本語) にあります。

---

## What it does

- While **Caps Lock is ON**, closing the lid does **not** put the PC to sleep.
- Turning **Caps Lock OFF** restores your original power plan.
- While active, closing the lid covers **all monitors (including external HDMI displays) with a full-screen black overlay**, and opening the lid removes it. This is an instant visual blackout; it does not touch display power at that moment.
- **Remote-safe mode (`REMOTE_SAFE`, default `true`).** While active, the tool holds `ES_DISPLAY_REQUIRED` to keep the display powered, so the machine never enters the display-off / **Modern Standby (S0)** connected-standby path that would otherwise throttle the network and drop a live remote session (Claude Code / SSH / RDP). This is the robust "don't touch my remote connection" guarantee — `ES_SYSTEM_REQUIRED` alone can't prevent S0 connected-standby. **Trade-off:** the idle real-power-off below is disabled while active (backlight stays on); the lid-close black overlay still blacks out the screen. Set `REMOTE_SAFE := false` to restore the old power-saving behavior.
- (When `REMOTE_SAFE := false`) after **a set idle time (default 5 minutes) with no keyboard/mouse input**, the OS turns off all monitors via its normal idle path (real power saving). The system stays awake, so background work keeps running. Any input restores the display.
  - It does **not** use `SC_MONITORPOWER` (which drops Modern-Standby machines to full standby). It relies on the OS idle display-off (DPMS), which is safe.
  - The delay is the `DISPLAY_OFF_SECONDS` constant near the top of the script (default `300`). Set `0` to disable and inherit your plan's display-off setting.
  - **Important:** while any app holds a *DISPLAY power request* (screen capture, video playback, some conferencing apps, anything using `ES_DISPLAY_REQUIRED`), Windows keeps the display on and ignores this timeout. Check holders with `powercfg /requests` (admin). **The black overlay still blacks out the screen on lid close even in that case.**
- While active, the wireless adapter is also pinned to **Maximum Performance (power-saving off)** in the temporary plan (belt-and-suspenders alongside remote-safe mode). Toggle with the `KEEP_WIFI_AWAKE` constant (default `true`); the change lives only in the temporary plan and is discarded on Caps OFF.
- If the battery is low (default ≤15% and AC not confirmed), it disengages on its own to stay safe.

### Safety-oriented design

- **Your original power plan is never modified.** On each Caps ON it *duplicates* the current plan, changes only the duplicate's lid-close action to "do nothing", and activates it. On OFF it switches back and deletes the duplicate.
- All power-plan operations go through the native `powrprof.dll` API — no `powercfg.exe` / `cmd.exe` subprocesses.
- A restore journal is kept at `%LOCALAPPDATA%\win-05410-n\state.ini` (GUIDs only).
- Startup self-heal and a manual `/cleanup` argument recover from abnormal exits or a corrupt journal.

## Requirements

- Windows 10 / 11
- [AutoHotkey v2.0+](https://www.autohotkey.com/) (does **not** run on v1)
- **No administrator rights** required (it only touches your own user's power plans).

Tested on: Windows 11, internal + HDMI external display, Modern Standby (S0) hardware.

## Install / Run

1. Install [AutoHotkey v2](https://www.autohotkey.com/).
2. Put `win-05410-n.ahk` anywhere (e.g. `C:\tools\win-05410-n\`).
3. Double-click it, or run:
   ```
   "<path to AutoHotkey64.exe>" "<path to win-05410-n.ahk>"
   ```
   `AutoHotkey64.exe` location varies, e.g. `C:\Program Files\AutoHotkey\v2\AutoHotkey64.exe` or `%LOCALAPPDATA%\Programs\AutoHotkey\v2\AutoHotkey64.exe`.

It runs in the tray (tooltip shows "Idle" / "Active").

### Start automatically at logon

On **first run** the tool asks (once) whether to register itself to run at logon. You can also toggle it any time from the **tray menu → "Start at logon"** (checkmark = registered). It creates/removes a shortcut in your Startup folder pointing at the current script — no admin needed.

Prefer to do it manually? `Win + R` → `shell:startup`, then create a shortcut whose **Target** is `"<path to AutoHotkey64.exe>" "<path to win-05410-n.ahk>"`.

> This starts *after* logon — it is not a pre-logon or service start. If you move the `.ahk`, re-toggle from the tray to fix the shortcut path.

## Usage

- **Enable:** Caps Lock **ON**.
- **Disable:** Caps Lock **OFF**.

While active, closing the lid blacks out all monitors; after 5 min idle they power off; any input restores them.

## Recovery / Uninstall

### `/cleanup` (recover without the resident process)

If a plan is somehow left in the "lid close = do nothing" state, run:
```
"<path to AutoHotkey64.exe>" "<path to win-05410-n.ahk>" /cleanup
```
It restores the original plan from the journal if present; otherwise it just writes the current plan's lid-close action back to Sleep (the original plan *name* can't be recovered).

### Uninstall (in this order)

1. Turn off auto-start from the tray menu ("Start at logon"), or delete the Startup shortcut.
2. **Exit normally** from the tray icon (this runs the restore).
3. Run `/cleanup` once, just in case.
4. Optionally delete `%LOCALAPPDATA%\win-05410-n\`.

> **Note:** Task Manager's "End task" does **not** run the exit-time restore. Always exit from the tray.

## Known limitations / notes

- **Not a privacy screen or lock.** With the lid closed, external monitors keep showing their content until they power off (default 5 min idle). Lock yourself (Win+L) if you need to hide content.
- **Power-off is idle-based, not instant,** and is suppressed while any app holds a DISPLAY power request (see above). The black overlay is the instant, always-works part.
- **Caps Lock is the switch.** If Caps is already ON at startup, suppression may engage unintentionally.
- **Modern Standby (S0)** hardware may make sleep suppression behave hardware-dependently.
- **No restore on force-kill.** End task / crash / power loss skip the exit-time restore, and one temp plan (`win-05410-n-temp`) may remain. Startup self-heal or `/cleanup` reclaims it; if the journal is corrupt, the original plan *name* may not be recoverable.
- **Same-user spoofing not prevented.** The friendly-name marker (`win-05410-n-temp`) ownership check guards against corruption, coincidence, and overwriting a user-set "do nothing"; it does not defend against another same-privilege process forging the marker.
- **Don't run renamed copies concurrently** — they share the state file and can conflict. Run a single instance.
- **Managed/work devices** may conflict with organizational power policies.

## Privacy

- No network, no telemetry, no external process launches.
- `%LOCALAPPDATA%\win-05410-n\state.ini` stores power-plan **GUIDs only** — no personal data.

## Keywords

AutoHotkey v2 · Windows 10/11 · clamshell mode · lid-closed / lid-shut · keep laptop awake · prevent sleep on lid close · external-monitor-only · disable lid-close sleep · caps-lock toggle · blackout overlay · monitor power-off / DPMS · powrprof.dll · power plan · tray utility · no admin.

## License

[MIT](LICENSE) — commercial use, modification, redistribution permitted. No warranty.

---

<a name="日本語"></a>

# 日本語

**Caps Lock を ON にしている間だけ、ノートPCの蓋を閉じてもスリープしないようにする常駐ツール。** 蓋を閉じると全モニターを黒い全画面で覆い、数分間無操作ならモニターを実際に電源オフにする。単一ファイルの [AutoHotkey v2](https://www.autohotkey.com/) 製。UIメッセージは英語(この日本語READMEは説明用)。

## 何をするか

- **Caps Lock ON** の間だけ「蓋を閉じてもスリープしない」を有効化。
- **Caps Lock OFF** で元の電源プランに戻す。
- 有効化中に蓋を閉じると全モニター(外部HDMI含む)を**黒い全画面オーバーレイ**で覆い、開けると戻す。即時の見た目の暗転で、この瞬間はディスプレイ電源には触れない。
- **リモート無影響モード(`REMOTE_SAFE`, 既定`true`)。** 抑止中は `ES_DISPLAY_REQUIRED` を立ててディスプレイを常時オンに保ち、**Modern Standby(S0)** の画面オフ→接続待機経路そのものに入らせない。これによりリモート接続(Claude Code / SSH / RDP)が構造的に切れない(`ES_SYSTEM_REQUIRED` だけではS0接続待機を止められない)。**代償**:下記のアイドル実電源オフ(省電力)は稼働中無効(バックライト点灯継続)。蓋閉じの黒オーバーレイは従来通り出る。`REMOTE_SAFE := false` で従来の省電力動作に戻す。
- (`REMOTE_SAFE := false` の場合)**一定時間(既定5分)無操作**なら、OS標準のアイドル経路で全モニターを実際に電源オフにする(システムは起きたまま=裏の処理は継続)。入力で復帰。
  - `SC_MONITORPOWER`(Modern Standby機でシステムごとスタンバイに落ちる)は使わず、OSのアイドル・ディスプレイオフ(DPMS)に載せる。
  - 秒数はスクリプト冒頭 `DISPLAY_OFF_SECONDS`(既定300)。`0` で無効化(元プラン設定を継承)。
  - **重要**: 他アプリが「DISPLAY電源要求」(画面キャプチャ・動画再生・一部会議アプリ・`ES_DISPLAY_REQUIRED` 使用アプリ)を保持中は、Windows仕様でこのタイムアウトが無視され実電源オフにならない(`powercfg /requests` で確認)。**その場合でも蓋閉じ時の黒オーバーレイで見た目は暗転する。**
- 抑止中は一時プラン側でワイヤレスアダプタも**最大パフォーマンス(省電力オフ)**に固定する(リモート無影響モードの二重の保険)。冒頭の `KEEP_WIFI_AWAKE`(既定`true`)で切替可能。変更は一時プランにのみ入り、Caps OFF で破棄される。
- バッテリー残量が低い(既定15%以下・AC未確認)場合は自ら抑止解除。

### 設計上の要点(安全性)

- **元の電源プランは書き換えない。** Caps ON のたびに現在のプランを複製し、複製側だけ蓋閉じ動作を「何もしない」に変えてアクティブ化。OFF で戻し複製削除。
- 電源プラン操作はすべて `powrprof.dll` ネイティブAPI(`powercfg.exe`/`cmd.exe` 不使用)。
- 復元用ジャーナルは `%LOCALAPPDATA%\win-05410-n\state.ini`(中身はGUIDのみ)。
- 起動時自己修復と手動復旧 `/cleanup` を装備。

## 動作要件

- Windows 10 / 11
- [AutoHotkey v2.0 以降](https://www.autohotkey.com/)(v1不可)
- 管理者権限**不要**。

実機確認済み: Windows 11、内蔵 + HDMI外部ディスプレイ、Modern Standby(S0)機種。

## インストール / 起動

1. [AutoHotkey v2](https://www.autohotkey.com/) をインストール。
2. `win-05410-n.ahk` を任意のフォルダに配置(例 `C:\tools\win-05410-n\`)。
3. ダブルクリック、または `"<AutoHotkey64.exe のパス>" "<win-05410-n.ahk のパス>"` で起動。
   - AutoHotkey64.exe の場所例: `C:\Program Files\AutoHotkey\v2\AutoHotkey64.exe` / `%LOCALAPPDATA%\Programs\AutoHotkey\v2\AutoHotkey64.exe`

タスクトレイに常駐(ツールチップは "Idle" / "Active")。

### ログオン時に自動起動

**初回起動時**に自動起動登録するかを1度だけ尋ねる。**トレイメニュー →「Start at logon」**でいつでも切替可(チェック=登録中)。現在のスクリプトを指すショートカットをスタートアップフォルダに作成/削除する(管理者権限不要)。

手動でやるなら `Win + R` → `shell:startup` で、リンク先を `"<AutoHotkey64.exe>" "<win-05410-n.ahk>"` にしたショートカットを置く。

> ログオン**後**の起動で、ログオン前起動・サービス化ではない。`.ahk` を移動したらトレイから再トグルするとパスが直る。

## 使い方

- **有効化**: Caps Lock **ON** / **解除**: **OFF**。
- 抑止中に蓋を閉じると全モニターが黒くなり、5分無操作で電源オフ、入力で復帰。

## 復旧 / アンインストール

### `/cleanup`

電源プランが「蓋閉じ=何もしない」のまま残った場合: `"<AutoHotkey64.exe>" "<win-05410-n.ahk>" /cleanup`。ジャーナルがあれば元プラン復元、無ければ現在プランの蓋閉じ設定だけをスリープに戻す(元のプラン名は復元不可)。

### アンインストール(この順で)

1. トレイメニュー「Start at logon」をオフ(またはスタートアップのショートカット削除)。
2. トレイから**通常終了**(復元が走る)。
3. 念のため `/cleanup` を1回。
4. 必要なら `%LOCALAPPDATA%\win-05410-n\` 削除。

> **注意**: タスクマネージャーの「タスクの終了」は終了時復元を実行しない。必ずトレイから通常終了。

## 既知の限界 / 注意

- **目隠し・ロック画面ではない。** 蓋を閉じても外部モニターは電源オフ(既定5分)まで内容を表示。隠したいときは自分でロック(Win+L)。
- **電源オフはアイドル基準・即時でない**うえ、DISPLAY電源要求を持つアプリがある間は抑止される(上記)。即時・確実なのは黒オーバーレイの方。
- **Caps Lock が制御スイッチ。** 起動時に既にCaps ONだと意図せず有効化され得る。
- **Modern Standby(S0)機種**ではスリープ抑止の効きがハード依存になり得る。
- **強制終了時は復元不可。** End Task・クラッシュ・電源断は終了時復元をスキップし、一時プラン(`win-05410-n-temp`)が1つ残り得る。次回起動の自己修復か `/cleanup` で回収(ジャーナル破損時は元プラン名まで戻せないことがある)。
- **同一ユーザー権限内の偽装は防げない。** マーカー(`win-05410-n-temp`)による所有判定は破損・偶然・ユーザー設定の誤上書き防止用。同権限の別プロセスによる偽装までは防げない。
- **改名コピーの同時実行は避ける**(状態ファイル共有で競合)。単一運用。
- **業務/管理対象端末**では組織の電源ポリシーと競合し得る。

## プライバシー

- ネットワーク通信・テレメトリ・外部プロセス起動なし。
- `state.ini` は電源プランの**GUIDのみ**保存、個人情報なし。

## ライセンス

[MIT](LICENSE) — 商用利用・改変・再配布可。無保証。
