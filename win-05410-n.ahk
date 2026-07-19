#Requires AutoHotkey v2.0
#SingleInstance Force

; win-05410-n: Caps Lock ON の間、スリープ抑止 + 蓋を閉じてもスリープしない常駐ツール。
; 外部ディスプレイ接続時は、蓋開閉に追従してモニター電源だけをON/OFFする(システムは眠らせない)。
;
; 設計方針:
; - 元の電源プランは一切書き換えない。Caps ON のたびに現在のプランを複製し、
;   複製のほうだけ蓋閉じ動作を「何もしない」に変更してアクティブにする。
; - 電源プラン操作は powercfg.exe / cmd.exe を一切経由せず、powrprof.dll のネイティブAPIを
;   直接呼ぶ(サブプロセス起動なし・一時ファイルなし・テキスト出力のパースなし)。
; - GUID は外部(state ファイル・ネイティブAPIの戻り値)から読むたびに厳密検証する。
; - 各ステップは実行後にレジストリ/アクティブGUIDを読み直して検証し、
;   失敗時は作成物をロールバックして state を残す(次回起動時の自己修復に委ねる)。
; - 状態遷移は「成功したときだけ last を更新」を徹底し、失敗時は毎秒自動リトライする。
;   ただし永続的な失敗に備えて連続失敗回数の上限(サーキットブレーカー)を設ける。
;   サーキットブレーカー発動時も電源プラン復元を1回試みてから停止する。
; - Tick()・起動処理は例外を握りつぶすが、その場合も retryCount を必ず加算する
;   (加算漏れは無制限リトライ=孤児プラン増殖につながるため)。
; - ExitHandler は各後片付けステップを個別の try で囲み、1ステップの失敗が
;   後続のクリーンアップを止めないようにする(強制終了時は呼ばれない点は変わらない)。
;
; 公開配布時の安全網:
; - 起動引数 `/cleanup` で、常駐プロセスなしでも電源プランを安全な状態に戻せる。
;   ジャーナル(state.ini)が正常ならそれで復元、失われていれば現在のプランの
;   蓋閉じ設定だけをスリープ(既定)に書き戻す(元のプラン名までは復元できない)。
;
; 既知の限界(意図的に対応を見送った点):
; - 異常終了直後は孤児プラン(win-05410-n-temp)が1つ残り得る
;   (次回起動時の自己修復・`/cleanup`・Activate()側のガードで実害は限定的)。
; - Modern Standby(S0)機種では ES_SYSTEM_REQUIRED の効き方がハードウェア依存になり得る。
; - 黒画面オーバーレイは見た目だけを暗転させるものであり、キーボード/マウス入力を
;   ブロックしない(フォーカスを奪わない設計のため)。画面が黒くても背後のアプリは
;   入力を受け取り続けるので、覗き見防止やロック画面の代替としては使わないこと。
; - 現在アクティブなプランが「蓋閉じ=何もしない」かつ win-05410-n の作成マーカー
;   (表示名 "win-05410-n-temp") を持たない場合、自動復旧(自己修復・/cleanup)は
;   一切書き換えない。ユーザーが意図的に設定した内容を誤って上書きしないためだが、
;   同一ユーザー権限で動く別プロセスがこのマーカーを偽装することまでは防げない。

SUB_BUTTONS := "4f971e89-eebd-4455-a8de-9e59040e7347"
LIDACTION   := "5ca83367-6e45-459f-a27b-476b1d01c936"

; ディスプレイ電源オフのアイドル時間設定(電源プラン内)。
; SUB_VIDEO\VIDEOIDLE = 「次の時間が経過後にディスプレイの電源を切る」秒数。
SUB_VIDEO := "7516b95f-f776-4464-8c53-06167f40cc99"
VIDEOIDLE := "3c0bc021-c8a8-4e07-a973-6b14cbcb2b7e"
; 一時プラン(蓋閉じ抑止中)でモニターを実際に電源オフにするまでのアイドル秒数。
; SC_MONITORPOWER(Modern Standbyでシステムごとスタンバイに落ちる)やDDC/CI(ハード依存で無応答の
; ことがある)は使わず、OS標準のアイドル・ディスプレイオフ(DPMS)経路に載せる。ES_DISPLAY_REQUIRED
; は立てていないので、キー入力が無ければこの秒数後にOSが全モニターを実電源オフにする(システムは
; ES_SYSTEM_REQUIREDで起きたまま)。0にするとこの制御をせず、元プランのディスプレイオフ設定を継承する。
; 注意: 他アプリがDISPLAY電源要求(ES_DISPLAY_REQUIRED / 画面キャプチャ等)を保持している間は、
; OSはこのタイムアウトを無視してディスプレイを点灯し続ける(Windowsの電源要求仕様)。その場合でも
; 蓋閉じ時の黒画面オーバーレイ(下記)で見た目は暗転する。`powercfg /requests` で保持元を確認できる。
DISPLAY_OFF_SECONDS := 300  ; 5分

; ワイヤレスアダプタの省電力モード(電源プラン内)。Modern Standby(S0)機では、画面オフを機に
; 接続待機へ落ちてWi-Fi無線が省電力ポーリングに入り、リモート接続(SSH/RDP/Claude Code等)が
; 切れることがある。ES_SYSTEM_REQUIREDではS0接続待機を止められないため、一時プラン側で無線を
; 「最大パフォーマンス(=省電力オフ, 値0)」に固定し、稼働中だけ無線を寝かせないようにする。
; 一時プランはOFF時に丸ごと削除するので元プランは無傷。false にするとこの制御をしない。
; SUB_WIFI\WIFI_PSM = 「ワイヤレスアダプターの設定 > 省電力モード」。
KEEP_WIFI_AWAKE := true
SUB_WIFI := "19cbb8fa-5279-450e-9fac-8a3d5fea2742"
WIFI_PSM := "12bbebe6-58d6-4636-95bb-3217ef867c1a"

; リモート無影響モード。true の間、抑止中は ES_DISPLAY_REQUIRED も立ててディスプレイを常時オンに
; 保つ。Modern Standby(S0)機は画面オフを機に接続待機へ落ちてネットワークが絞られ、リモート接続
; (Claude Code / SSH / RDP)が切れる。ES_SYSTEM_REQUIRED だけではS0接続待機を止められないので、
; 画面オフ経路そのものに入らせないことで構造的に切断を防ぐ。
; 代償: 稼働中はツールのアイドル・ディスプレイ実電源オフ(省電力)が無効になる(バックライト点灯継続)。
; 蓋閉じ時の黒画面オーバーレイは従来通り出るため見た目は暗転する。false にすると従来動作(省電力優先)。
REMOTE_SAFE := true

ES_CONTINUOUS        := 0x80000000
ES_SYSTEM_REQUIRED   := 0x00000001
ES_DISPLAY_REQUIRED  := 0x00000002
awake  := ES_CONTINUOUS | ES_SYSTEM_REQUIRED | (REMOTE_SAFE ? ES_DISPLAY_REQUIRED : 0)
normal := ES_CONTINUOUS

LOW_BATTERY_THRESHOLD := 15  ; %。AC接続が確認できない状態でこれ以下ならwin-05410-nは自ら手を引く
MAX_RETRY := 5               ; 連続失敗の上限(サーキットブレーカー)

; 蓋閉じ動作を「何もしない」にするだけでは外部ディスプレイ(HDMI等)は点いたままになる。
; 抑止中(Caps ON)に限り、蓋の開閉イベント自体をOSの電源設定通知(GUID_LIDSWITCH_STATE_CHANGE)
; で検知し、全モニターを覆う黒い全画面ウィンドウで見た目だけ暗転させる/戻す。
; 注意: 当初 SC_MONITORPOWER(モニターだけ電源オフ)を使ったが、Modern Standby(S0)機種では
; このメッセージ送信自体がOSに「システムを低電力待機に入れてよい合図」と解釈され、
; ES_SYSTEM_REQUIREDを設定していてもシステムごとスタンバイに入ってしまう不具合を実機で確認した
; (イベントログ Kernel-Power ID 506 の理由が "SC_MONITORPOWER" と記録される)。
; そのため電源状態に一切触れない黒画面オーバーレイ方式に変更した。
GUID_LIDSWITCH_STATE_CHANGE := "BA3E0F4D-B817-4094-A2D1-D56379E6A0F3"
PBT_POWERSETTINGCHANGE      := 0x8013
WM_POWERBROADCAST           := 0x0218
lidNotifyHandle := 0  ; 登録失敗時は0のままにし、モニター制御機能だけ無効化する
lastLidState := 1     ; 1=開いている(既定)。0=閉じている。last(抑止中か)に関わらず常に最新の蓋状態を追跡する

; --- 保存先(A_LocalAppDataではなくEnvGetを使う。空値・作成失敗を検証する) ---
localAppData := EnvGet("LOCALAPPDATA")
if (localAppData = "") {
    TrayTip("win-05410-n: LOCALAPPDATA is unavailable; using a temp folder.", "win-05410-n - Warning")
    localAppData := A_Temp
}
dataDir   := localAppData "\win-05410-n"
try {
    if !DirExist(dataDir)
        DirCreate(dataDir)
} catch as e {
    TrayTip("win-05410-n: Could not create the data folder (" e.Message "). Exiting.", "win-05410-n - Error")
    ExitApp()
}
stateFile := dataDir "\state.ini"

lastErrorShown := ""
retryCount := 0
lastActivateBlocked := false

; --- /cleanup: 常駐プロセスなしでも電源プランを安全な状態に戻すための一回限りの起動引数 ---
; #SingleInstance Force により、既存の常駐プロセスがあれば先に通常終了(ExitHandlerでの復元)が走ってから
; このプロセスが起動する。ジャーナルが既に無い/壊れている場合のみ、下のフォールバック処理に入る。
; OnExit(ExitHandler)より前に判定することで、cleanupモードのExitAppがExitHandlerの
; Deactivate()を二重実行して正規ジャーナルを誤ってuntrusted退避するのを防ぐ。
if (A_Args.Length > 0 && A_Args[1] = "/cleanup") {
    RunCleanup()
    ExitApp()
}

; #SingleInstance Force はスクリプトパス基準の識別のため、昇格差(常駐=昇格/起動=非昇格でUIPIにより
; 旧プロセスを終了できない)や別名コピー起動をすり抜けて常駐プロセスが2つ併存し得る。
; その場合、片方のリトライ失敗がもう片方の一時プランを横から復元・削除してしまう(相互破壊)ため、
; 名前付きMutexで常駐モードだけは確実に単一化する。
if (DllCall("CreateMutexW", "Ptr", 0, "Int", 1, "WStr", "Local\win-05410-n-singleton", "Ptr") && DllCall("GetLastError", "UInt") = 183)
    ExitApp()

; --- OnExit は副作用のある操作(自己修復)より前に登録する ---
OnExit(ExitHandler)

; =========================================================================
; 低レベルヘルパー
; =========================================================================

IsGuid(s) {
    return RegExMatch(s, "i)^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$") ? true : false
}

; GUID文字列(ブレース有無どちらでも可)をWin32 API用のバイト列に変換する
GuidToBuffer(guidStr) {
    s := (SubStr(guidStr, 1, 1) = "{") ? guidStr : "{" guidStr "}"
    buf := Buffer(16, 0)
    hr := DllCall("ole32.dll\CLSIDFromString", "WStr", s, "Ptr", buf, "Int")
    return (hr = 0) ? buf : ""
}

; GUIDバイト列(ポインタ)を検証済み文字列(ブレースなし)に変換する。不正な場合は ""。
BufferToGuidString(ptr) {
    strBuf := Buffer(80, 0)
    DllCall("ole32.dll\StringFromGUID2", "Ptr", ptr, "Ptr", strBuf, "Int", 39)
    s := StrGet(strBuf, "UTF-16")
    g := SubStr(s, 2, 36)
    return IsGuid(g) ? g : ""
}

; アクティブな電源プランのGUIDをネイティブAPIで取得する(サブプロセス起動・一時ファイル不要)。
GetActiveSchemeGuid() {
    pGuid := 0
    result := DllCall("powrprof.dll\PowerGetActiveScheme", "Ptr", 0, "Ptr*", &pGuid)
    if (result != 0 || pGuid = 0)
        return ""
    try
        g := BufferToGuidString(pGuid)
    finally
        DllCall("kernel32.dll\LocalFree", "Ptr", pGuid)
    return g
}

GetBatteryInfo() {
    buf := Buffer(12, 0)
    ok := DllCall("GetSystemPowerStatus", "Ptr", buf)
    if !ok
        return {ok: false, ac: -1, percent: -1}
    return {ok: true, ac: NumGet(buf, 0, "UChar"), percent: NumGet(buf, 2, "UChar")}
}

; ACが「確実に接続中(1)」と確認できない限り、バッテリー切れリスクとして保守的に扱う。
; API失敗・残量不明(255)も「安全側に倒して停止」対象に含める。
ShouldEmergencyStop(bat) {
    global LOW_BATTERY_THRESHOLD
    if !bat.ok
        return true
    if (bat.ac = 1)
        return false  ; AC接続確実 → 対象外
    if (bat.percent = 255)
        return true  ; AC未確認かつ残量不明。閾値比較できないため安全側(停止)に倒す
    return (bat.percent <= LOW_BATTERY_THRESHOLD)
}

BatteryReasonText(bat) {
    if !bat.ok
        return "battery status unavailable (failing safe)"
    return "battery low (" bat.percent "%)"
}

; 無人稼働中に処理を止めないよう、通常の通知は全てTrayTip(非ブロッキング)で行う
ShowOnce(msg, isError := true) {
    global lastErrorShown
    if (msg = lastErrorShown)
        return
    lastErrorShown := msg
    TrayTip(msg, isError ? "win-05410-n - Error" : "win-05410-n")
}

; サーキットブレーカー発動など「もう自動では続行しない」場面でのみブロッキング表示を使う
ShowFatal(msg) {
    try MsgBox(msg, "win-05410-n - Attention", "IconX")
}

ClearShown() {
    global lastErrorShown, retryCount
    lastErrorShown := ""
    retryCount := 0
}

UpdateTip(on) {
    A_IconTip := on
        ? "win-05410-n: Active (lid-close won't sleep)"
        : "win-05410-n: Idle"
}

; =========================================================================
; ログオン時自動起動(スタートアップ登録) — 勝手には登録せず、初回オプトイン + トレイトグル
; =========================================================================

; A_Startup = 現ユーザーのスタートアップフォルダ。管理者権限不要。
StartupLnkPath() {
    return A_Startup "\win-05410-n.lnk"
}

IsStartupRegistered() {
    return FileExist(StartupLnkPath()) ? true : false
}

; 現在の実行ファイル/スクリプトを指すショートカットを作成(既存は上書き=パス修正も兼ねる)。
; コンパイル版(.exe)ならexe直、未コンパイルならAutoHotkey本体+スクリプトパスを引数に。
RegisterStartup() {
    try {
        sc := ComObject("WScript.Shell").CreateShortcut(StartupLnkPath())
        if A_IsCompiled {
            sc.TargetPath := A_ScriptFullPath
            sc.Arguments := ""
        } else {
            sc.TargetPath := A_AhkPath
            sc.Arguments := '"' A_ScriptFullPath '"'
        }
        sc.WorkingDirectory := A_ScriptDir
        sc.Description := "win-05410-n"
        sc.Save()
        return IsStartupRegistered()
    } catch {
        return false
    }
}

UnregisterStartup() {
    try {
        if FileExist(StartupLnkPath())
            FileDelete(StartupLnkPath())
        return !IsStartupRegistered()
    } catch {
        return false
    }
}

UpdateStartupMenuCheck() {
    if IsStartupRegistered()
        A_TrayMenu.Check("Start at logon")
    else
        A_TrayMenu.Uncheck("Start at logon")
}

ToggleStartup(*) {
    if IsStartupRegistered() {
        if UnregisterStartup()
            TrayTip("win-05410-n: Auto-start disabled.", "win-05410-n")
        else
            TrayTip("win-05410-n: Failed to disable auto-start.", "win-05410-n - Error")
    } else {
        if RegisterStartup()
            TrayTip("win-05410-n: Auto-start enabled (from next logon).", "win-05410-n")
        else
            TrayTip("win-05410-n: Failed to enable auto-start.", "win-05410-n - Error")
    }
    UpdateStartupMenuCheck()
}

; トレイメニューにトグルを足し、初回起動時のみ未登録なら登録を提案する(以後は尋ねない)。
SetupStartupMenu() {
    global dataDir
    A_TrayMenu.Add()  ; 区切り線
    A_TrayMenu.Add("Start at logon", ToggleStartup)
    UpdateStartupMenuCheck()

    marker := dataDir "\.installed"
    if FileExist(marker)
        return
    try FileAppend("1", marker)
    if IsStartupRegistered()
        return  ; 既に(手動等で)登録済みなら尋ねない
    res := MsgBox("Register win-05410-n to start automatically at logon?`n(You can change this any time from the tray menu.)", "win-05410-n - Setup", "YesNo Icon?")
    if (res = "Yes")
        RegisterStartup()
    UpdateStartupMenuCheck()
}

; =========================================================================
; 蓋開閉イベント検知 → モニター電源制御(システムはスリープさせない)
; =========================================================================

RegisterLidNotification() {
    global GUID_LIDSWITCH_STATE_CHANGE
    buf := GuidToBuffer(GUID_LIDSWITCH_STATE_CHANGE)
    if (buf = "")
        return 0
    ; DEVICE_NOTIFY_WINDOW_HANDLE = 0。A_ScriptHwndはAutoHotkeyが内部で持つメッセージ受信用ウィンドウ
    return DllCall("RegisterPowerSettingNotification", "Ptr", A_ScriptHwnd, "Ptr", buf, "UInt", 0, "Ptr")
}

; lParamはPOWERBROADCAST_SETTING構造体へのポインタ。先頭16バイトがGUID(オフセット0)。
IsLidGuid(structPtr) {
    global GUID_LIDSWITCH_STATE_CHANGE
    return (BufferToGuidString(structPtr) = GUID_LIDSWITCH_STATE_CHANGE)
}

; 全モニター(仮想スクリーン全体)を覆う黒いウィンドウを1つだけ作り、Show/Hideで使い回す。
; 電源プランやディスプレイ電源そのものには一切触れないので、Modern Standby誤爆が起きない。
; +E0x08080020 = WS_EX_NOACTIVATE(フォーカスを奪わない) | WS_EX_TRANSPARENT(ヒットテスト透過)
;                | WS_EX_LAYERED(0x80000)。WS_EX_TRANSPARENT単独は同一スレッドのウィンドウ間
; にしか効かず、他プロセスのウィンドウへのクリック透過にはWS_EX_LAYERED併用が必須
; (欠けていると、オーバーレイ表示中は全マウスクリックがオーバーレイに吸われ背後に届かない)。
; WS_EX_LAYEREDウィンドウはSetLayeredWindowAttributes(WinSetTransparent)を呼ぶまで描画されない。
; オーバーレイが何らかの理由で表示されたままになっても、他の操作をブロックしないようにする。
; 注意: WinSetTransparentは隠しウィンドウを既定(DetectHiddenWindows off)では対象にできず
; 「Target window not found」で例外→起動時auto-execute全体がクラッシュする。Show前(=まだ表示前)
; または隠し状態で確実に適用するため、DetectHiddenWindowsを一時的にonにして囲む。
CreateBlackoutGui() {
    g := Gui("-Caption +AlwaysOnTop +ToolWindow -DPIScale +E0x08080020")
    g.BackColor := "000000"
    ResizeBlackoutToVirtualScreen(g)
    prevDHW := A_DetectHiddenWindows
    DetectHiddenWindows(true)
    try WinSetTransparent(255, "ahk_id " g.Hwnd)
    DetectHiddenWindows(prevDHW)
    g.Show("NoActivate Hide")
    return g
}

ResizeBlackoutToVirtualScreen(g) {
    x := SysGet(76)  ; SM_XVIRTUALSCREEN
    y := SysGet(77)  ; SM_YVIRTUALSCREEN
    w := SysGet(78)  ; SM_CXVIRTUALSCREEN
    h := SysGet(79)  ; SM_CYVIRTUALSCREEN
    try g.Move(x, y, w, h)
}

; 抑止中にモニター構成が変わっても(外部ディスプレイの接続/切断・解像度変更)、
; 次回蓋を閉じたときに全画面を覆えるよう、仮想スクリーンサイズを追従させる。
OnDisplayChange(wParam, lParam, msg, hwnd) {
    global blackoutGui
    try ResizeBlackoutToVirtualScreen(blackoutGui)
}

ShowBlackout() {
    global blackoutGui
    try blackoutGui.Show("NoActivate")
}

HideBlackout() {
    global blackoutGui
    try blackoutGui.Hide()
}

; 蓋状態は常に記録するが、黒画面の表示/非表示は抑止中(last=1)のときだけ追従させる。
; 抑止中でなければ元の電源プランの挙動(通常スリープ等)に委ねるため画面には触れない。
OnPowerBroadcast(wParam, lParam, msg, hwnd) {
    global last, lastLidState, PBT_POWERSETTINGCHANGE
    if (wParam != PBT_POWERSETTINGCHANGE)
        return
    ; NULLのみ防御可能(他プロセスが不正な非NULLアドレスを送った場合はデリファレンスで
    ; クラッシュし得るが、同一ユーザー権限プロセスは元々TerminateProcess等で同じ結果を
    ; 直接起こせるため、既知の限界(L38)と同じ信頼境界内であり新たなリスクは生まない)。
    if (lParam = 0)
        return
    if !IsLidGuid(lParam)
        return
    ; POWERBROADCAST_SETTING: GUID(16) + DataLength(4, offset16) + Data[](offset20)
    ; GUID_LIDSWITCH_STATE_CHANGE のDataはDWORD(4バイト)で値は0/1のみと定義されている。
    ; 長さが一致しない・0/1以外の値は不正なメッセージとみなして無視する。
    dataLen := NumGet(lParam, 16, "UInt")
    if (dataLen != 4)
        return
    lidOpen := NumGet(lParam, 20, "UInt")  ; 0=閉じた, 1=開いた
    if (lidOpen != 0 && lidOpen != 1)
        return
    lastLidState := lidOpen
    if (last != 1)
        return
    if lidOpen
        HideBlackout()
    else
        ShowBlackout()
}

; =========================================================================
; 状態ファイル(復元用ジャーナル)
; =========================================================================

; 戻り値: "" (状態ファイルなし) / {temp,original,corrupt:false} / {corrupt:true} (壊れている)
ReadState() {
    global stateFile
    if !FileExist(stateFile)
        return ""
    temp := IniRead(stateFile, "state", "temp_guid", "")
    orig := IniRead(stateFile, "state", "original_guid", "")
    if (!IsGuid(temp) || !IsGuid(orig))
        return {corrupt: true}
    return {temp: temp, original: orig, corrupt: false}
}

; 一時ファイルに書いてから rename する(同一ボリューム上の rename は原子的)
WriteStateAtomic(tempGuid, originalGuid) {
    global stateFile
    tmp := stateFile ".tmp"
    try {
        if FileExist(tmp)
            FileDelete(tmp)
        IniWrite(tempGuid, tmp, "state", "temp_guid")
        IniWrite(originalGuid, tmp, "state", "original_guid")
        FileMove(tmp, stateFile, 1)
        return true
    } catch {
        return false
    }
}

; 存在しない = 削除済みとして成功扱い(冪等)
DeleteStateFile() {
    global stateFile
    try {
        if FileExist(stateFile)
            FileDelete(stateFile)
        return true
    } catch {
        return !FileExist(stateFile)
    }
}

; =========================================================================
; 電源プラン操作(すべてpowrprof.dllのネイティブAPI。powercfg.exe/cmd.exeは使わない)
; =========================================================================

VerifyLidZero(guid) {
    global SUB_BUTTONS, LIDACTION
    if !IsGuid(guid)
        return false
    try {
        regPath := "HKLM\SYSTEM\CurrentControlSet\Control\Power\User\PowerSchemes\" guid "\" SUB_BUTTONS "\" LIDACTION
        ac := RegRead(regPath, "ACSettingIndex")
        dc := RegRead(regPath, "DCSettingIndex")
        return (ac = 0 && dc = 0)
    } catch {
        return false
    }
}

SetActiveScheme(guid) {
    buf := GuidToBuffer(guid)
    if (buf = "")
        return false
    return (DllCall("powrprof.dll\PowerSetActiveScheme", "Ptr", 0, "Ptr", buf) = 0)
}

; 識別用の表示名/説明を書き込む(失敗しても致命的ではないため戻り値は見ない呼び出し側もある)
SetSchemeFriendlyName(guid, name) {
    buf := GuidToBuffer(guid)
    if (buf = "")
        return false
    strBuf := Buffer((StrLen(name) + 1) * 2, 0)
    StrPut(name, strBuf, "UTF-16")
    return (DllCall("powrprof.dll\PowerWriteFriendlyName", "Ptr", 0, "Ptr", buf, "Ptr", 0, "Ptr", 0, "Ptr", strBuf, "UInt", strBuf.Size) = 0)
}

SetSchemeDescription(guid, text) {
    buf := GuidToBuffer(guid)
    if (buf = "")
        return false
    strBuf := Buffer((StrLen(text) + 1) * 2, 0)
    StrPut(text, strBuf, "UTF-16")
    return (DllCall("powrprof.dll\PowerWriteDescription", "Ptr", 0, "Ptr", buf, "Ptr", 0, "Ptr", 0, "Ptr", strBuf, "UInt", strBuf.Size) = 0)
}

GetSchemeFriendlyName(guid) {
    buf := GuidToBuffer(guid)
    if (buf = "")
        return ""
    strBuf := Buffer(512, 0)
    sizeBuf := Buffer(4, 0)
    NumPut("UInt", strBuf.Size, sizeBuf, 0)
    result := DllCall("powrprof.dll\PowerReadFriendlyName", "Ptr", 0, "Ptr", buf, "Ptr", 0, "Ptr", 0, "Ptr", strBuf, "Ptr", sizeBuf)
    if (result != 0)
        return ""
    return StrGet(strBuf, "UTF-16")
}

; ジャーナル(state.ini)のGUIDやVerifyLidZeroだけでは「このプランがwin-05410-nが作成したもの」
; とは証明できない(改竄・偶然の一致・ユーザーが意図的に設定した「蓋閉じ=何もしない」との区別がつかない)。
; 蓋閉じ=0であることに加えて、作成時に書き込んだ表示名マーカーと一致することも要求し、
; 同一ユーザー権限内の改竄までは防げないが、破損・偶然の誤認・ユーザー設定の誤上書きは防ぐ。
IsOwnedScheme(guid) {
    if !VerifyLidZero(guid)
        return false
    return (GetSchemeFriendlyName(guid) = "win-05410-n-temp")
}

; CreateTempScheme内のロールバック専用ヘルパー。この時点のguidはPowerDuplicateSchemeが
; 直前に返した出自確実なものであり(まだ表示名マーカー・蓋閉じ設定の書込みが未完/未検証のため
; IsOwnedSchemeは満たせない)、CleanupScheme経由だと「所有者確認できず」何もせず終わってしまう。
; アクティブでないことだけ確認して直接削除する。
DeleteUnverifiedScheme(guid) {
    if !IsGuid(guid)
        return
    if (GetActiveSchemeGuid() = guid)
        return  ; アクティブなものは削除しない(安全側)
    buf := GuidToBuffer(guid)
    if (buf = "")
        return
    DllCall("powrprof.dll\PowerDeleteScheme", "Ptr", 0, "Ptr", buf)
}

; 存在しない、または自分が作成したものと確認できない場合は何もせず成功扱い(冪等・安全側)。
; 現在アクティブなGUIDは絶対に削除しない。
CleanupScheme(guid) {
    if !IsGuid(guid)
        return true
    if (GetActiveSchemeGuid() = guid)
        return false
    if !IsOwnedScheme(guid)
        return true
    buf := GuidToBuffer(guid)
    if (buf = "")
        return false
    delResult := DllCall("powrprof.dll\PowerDeleteScheme", "Ptr", 0, "Ptr", buf)
    return (delResult = 0)
}

; originalGuid を複製し(複製先GUIDはOSが払い出す)、蓋閉じ動作だけ0に変更する。
; 成功時は複製先GUIDを返す。失敗時は作成物をロールバックして "" を返す。
CreateTempScheme(originalGuid) {
    global SUB_BUTTONS, LIDACTION, SUB_VIDEO, VIDEOIDLE, DISPLAY_OFF_SECONDS
    global KEEP_WIFI_AWAKE, SUB_WIFI, WIFI_PSM, REMOTE_SAFE

    if !IsGuid(originalGuid)
        return ""

    srcBuf := GuidToBuffer(originalGuid)
    if (srcBuf = "")
        return ""

    destPtr := 0
    result := DllCall("powrprof.dll\PowerDuplicateScheme", "Ptr", 0, "Ptr", srcBuf, "Ptr*", &destPtr)
    if (result != 0 || destPtr = 0)
        return ""
    try
        destGuid := BufferToGuidString(destPtr)
    finally
        DllCall("kernel32.dll\LocalFree", "Ptr", destPtr)
    if (destGuid = "")
        return ""

    ; 表示名マーカーは IsOwnedScheme(復元・削除判定)の必須条件のため、書込み後に必ず検証する。
    ; 検証なしで戻り値を無視すると、マーカーなし一時プランがそのままActivateされ、
    ; 以後Deactivate/CleanupScheme/自己修復のいずれからもオーナー確認できず復旧不能になる。
    SetSchemeFriendlyName(destGuid, "win-05410-n-temp")
    SetSchemeDescription(destGuid, "temporary - safe to delete")
    if (GetSchemeFriendlyName(destGuid) != "win-05410-n-temp") {
        DeleteUnverifiedScheme(destGuid)
        return ""
    }

    destBuf    := GuidToBuffer(destGuid)
    subBuf     := GuidToBuffer(SUB_BUTTONS)
    settingBuf := GuidToBuffer(LIDACTION)
    if (destBuf = "" || subBuf = "" || settingBuf = "") {
        DeleteUnverifiedScheme(destGuid)
        return ""
    }

    resAC := DllCall("powrprof.dll\PowerWriteACValueIndex", "Ptr", 0, "Ptr", destBuf, "Ptr", subBuf, "Ptr", settingBuf, "UInt", 0)
    resDC := DllCall("powrprof.dll\PowerWriteDCValueIndex", "Ptr", 0, "Ptr", destBuf, "Ptr", subBuf, "Ptr", settingBuf, "UInt", 0)
    if (resAC != 0 || resDC != 0) {
        DeleteUnverifiedScheme(destGuid)
        return ""
    }

    if !VerifyLidZero(destGuid) {
        DeleteUnverifiedScheme(destGuid)
        return ""
    }

    ; ディスプレイ電源オフのアイドル秒数を短く設定する(ベストエフォート)。これで蓋を閉じて
    ; 入力が無ければ、OSが標準のアイドル経路で全モニターを実際に電源オフにする(SC_MONITORPOWER
    ; 不使用=Modern Standby誤爆なし)。書込み失敗しても抑止自体は成立するので致命的には扱わない。
    ; REMOTE_SAFE時はディスプレイを常時オン(ES_DISPLAY_REQUIRED)に保つため、実電源オフの
    ; 短縮タイムアウトは書かない(元プランの設定を継承。どのみち表示要求で電源オフは起きない)。
    if (DISPLAY_OFF_SECONDS > 0 && !REMOTE_SAFE) {
        vidSubBuf := GuidToBuffer(SUB_VIDEO)
        vidSetBuf := GuidToBuffer(VIDEOIDLE)
        if (vidSubBuf != "" && vidSetBuf != "") {
            DllCall("powrprof.dll\PowerWriteACValueIndex", "Ptr", 0, "Ptr", destBuf, "Ptr", vidSubBuf, "Ptr", vidSetBuf, "UInt", DISPLAY_OFF_SECONDS)
            DllCall("powrprof.dll\PowerWriteDCValueIndex", "Ptr", 0, "Ptr", destBuf, "Ptr", vidSubBuf, "Ptr", vidSetBuf, "UInt", DISPLAY_OFF_SECONDS)
        }
    }

    ; ワイヤレスアダプタを「最大パフォーマンス(省電力オフ, 値0)」に固定する(ベストエフォート)。
    ; Modern Standby機で画面オフ→接続待機時にWi-Fiが省電力へ落ちてリモート接続が切れるのを防ぐ。
    ; 書込み失敗しても抑止自体は成立するので致命的には扱わない(無線サブグループが無い有線専用機等)。
    if (KEEP_WIFI_AWAKE) {
        wifiSubBuf := GuidToBuffer(SUB_WIFI)
        wifiSetBuf := GuidToBuffer(WIFI_PSM)
        if (wifiSubBuf != "" && wifiSetBuf != "") {
            DllCall("powrprof.dll\PowerWriteACValueIndex", "Ptr", 0, "Ptr", destBuf, "Ptr", wifiSubBuf, "Ptr", wifiSetBuf, "UInt", 0)
            DllCall("powrprof.dll\PowerWriteDCValueIndex", "Ptr", 0, "Ptr", destBuf, "Ptr", wifiSubBuf, "Ptr", wifiSetBuf, "UInt", 0)
        }
    }

    return destGuid
}

; 成功した場合のみ true。失敗時は作成物・切替をロールバックする。
; ロールバック自体が確認できた場合のみ state を残さず終える。
Activate() {
    global lastActivateBlocked
    lastActivateBlocked := false

    cur := GetActiveSchemeGuid()
    if (cur = "")
        return false

    ; 現在のアクティブプラン自体が既に蓋閉じ=0になっている場合、過去の異常終了の
    ; 残骸、またはユーザーが意図的に設定した状態である可能性が高い。これを複製すると
    ; 壊れた設定を増殖させるため拒否する。この失敗は一過性API障害とは違い再試行しても
    ; 解消しない構造的な状態なので、呼び出し側でretryCountを加算させないフラグを立てる。
    if VerifyLidZero(cur) {
        lastActivateBlocked := true
        ShowOnce("win-05410-n: The current power plan already has lid-close disabled. Please check manually.")
        return false
    }

    temp := CreateTempScheme(cur)
    if (temp = "")
        return false

    if !WriteStateAtomic(temp, cur) {
        CleanupScheme(temp)
        return false
    }

    ok := SetActiveScheme(temp)
    active := GetActiveSchemeGuid()
    if (!ok || active != temp) {
        ; 切替自体が失敗しているはずなので、通常は cur のままだが念のため明示的に戻す
        SetActiveScheme(cur)
        rolledBack := (GetActiveSchemeGuid() = cur)
        if rolledBack {
            CleanupScheme(temp)
            DeleteStateFile()
        }
        ; ロールバック確認できなければ state を残し、次回リトライ・自己修復に委ねる
        return false
    }

    ok := DllCall("SetThreadExecutionState", "UInt", awake)
    if !ok {
        ; 抑止設定に失敗したので電源プランごと戻す
        SetActiveScheme(cur)
        if (GetActiveSchemeGuid() = cur) {
            CleanupScheme(temp)
            DeleteStateFile()
        }
        return false
    }

    return true
}

; 成功(=何も復元すべきものがない、または復元検証済み)なら true。
; 失敗時は state ファイルを残し、次回リトライ・次回起動時の自己修復に委ねる。
Deactivate() {
    st := ReadState()
    if (st = "")
        return true
    if st.corrupt {
        ; ジャーナルを先に退避してしまうと、次回のReadState()は""を返し「復元不要」と
        ; 誤認して次tickが偽の成功に収束する(蓋閉じ無効なプランがアクティブなまま黙認される)。
        ; 実際に復旧できた場合のみ退避し、できなければファイルを残して次回リトライに委ねる。
        result := FallbackRestoreLidSleep()
        if (result = "not_owned") {
            ; オーナーシップ確認不能(ユーザー設定の可能性)は設計上リトライしても解消しない。
            ; 無限リトライでサーキットブレーカーを誤発動させず、一度だけ警告して諦める。
            try FileMove(stateFile, stateFile ".corrupt-" A_Now, 1)
            ShowOnce("win-05410-n: The state file was corrupt. The current power plan is not eligible for auto-recovery. Please check manually (`win-05410-n.ahk /cleanup` recommended).", false)
            return true
        }
        if (result = "fixed" || result = "already_ok") {
            try FileMove(stateFile, stateFile ".corrupt-" A_Now, 1)
            return true
        }
        return false
    }

    cur := GetActiveSchemeGuid()
    if (cur != st.temp) {
        ; 既に外部要因(手動操作・別ツール)で別プランに切り替わっている。
        ; ユーザーの選択を上書きせず、tempの後片付けだけ行う。
        CleanupScheme(st.temp)
        DeleteStateFile()
        return true
    }

    ; ジャーナルのtemp_guidが現在アクティブなプランと一致していても、それだけでは
    ; win-05410-nが作成した一時プランである証明にならない(state.iniの改竄・破損対策)。
    ; オーナーシップ(蓋閉じ=0 かつ 表示名マーカー一致)を確認できない場合は、
    ; ユーザーの現在のプランを誤って書き換え/削除しないよう、切替せず中断する。
    if !IsOwnedScheme(cur) {
        ; corrupt分岐と同じ理由で、退避は実際に復旧できた場合のみ行う。
        ; ただし cur==st.temp かつ !IsOwnedScheme(cur) の時点で、FallbackRestoreLidSleep内の
        ; IsOwnedScheme判定も同じ理由で不一致になり得るため、"not_owned"はcorrupt分岐と同様に
        ; 「リトライしても解消しない」として一度だけ警告し諦める(無限リトライ→誤ブレーカー防止)。
        result := FallbackRestoreLidSleep()
        if (result = "not_owned") {
            try FileMove(stateFile, stateFile ".untrusted-" A_Now, 1)
            ShowOnce("win-05410-n: Could not verify power-plan ownership; auto-recovery skipped. Please check manually (`win-05410-n.ahk /cleanup` recommended).", false)
            return true
        }
        if (result = "fixed" || result = "already_ok") {
            try FileMove(stateFile, stateFile ".untrusted-" A_Now, 1)
            return true
        }
        return false
    }

    ok := SetActiveScheme(st.original)
    active := GetActiveSchemeGuid()
    if (!ok || active != st.original)
        return false  ; state を残す。タスクバーから手動で元のプランに戻すことも可能

    CleanupScheme(st.temp)  ; 失敗しても孤児プランが残るだけなので致命的ではない
    DeleteStateFile()
    return true
}

TrySuspend() {
    ok := DllCall("PowrProf.dll\SetSuspendState", "UChar", 0, "UChar", 0, "UChar", 0, "UChar")
    if !ok
        ShowOnce("win-05410-n: Auto-sleep failed. Watch your battery level.")
}

; =========================================================================
; /cleanup: 常駐プロセスなしでの復旧(公開配布時の安全網)
; =========================================================================

; 現在アクティブなプランの蓋閉じ設定だけをスリープ(既定)に書き戻す最終手段。
; オーナーシップ(蓋閉じ=0 かつ 表示名マーカー一致)を確認できたプランにしか書き込まない
; ("蓋閉じ=何もしない"をユーザー自身が意図的に設定していた場合に誤って上書きしないため)。
; 戻り値: "fixed"(復旧した) / "already_ok"(対応不要) / "not_owned"(自分のものと確認できず何もしていない) / "error"
FallbackRestoreLidSleep() {
    global SUB_BUTTONS, LIDACTION
    cur := GetActiveSchemeGuid()
    if (cur = "")
        return "error"
    if !VerifyLidZero(cur)
        return "already_ok"
    if !IsOwnedScheme(cur)
        return "not_owned"

    curBuf     := GuidToBuffer(cur)
    subBuf     := GuidToBuffer(SUB_BUTTONS)
    settingBuf := GuidToBuffer(LIDACTION)
    if (curBuf = "" || subBuf = "" || settingBuf = "")
        return "error"

    resAC := DllCall("powrprof.dll\PowerWriteACValueIndex", "Ptr", 0, "Ptr", curBuf, "Ptr", subBuf, "Ptr", settingBuf, "UInt", 1)
    resDC := DllCall("powrprof.dll\PowerWriteDCValueIndex", "Ptr", 0, "Ptr", curBuf, "Ptr", subBuf, "Ptr", settingBuf, "UInt", 1)
    if (resAC != 0 || resDC != 0) {
        ; 片方だけ書込み成功した不整合(ac=1,dc=0等)を放置すると、次回呼び出しの
        ; VerifyLidZero(ac=0&&dc=0)が偽になり「既に無効化されていない」と誤認して
        ; already_okを返し、SetActiveScheme未実行のままリトライ不能になる。
        ; 成功した側を0に戻し、蓋閉じ=0の整合状態(要修正のまま)を保つ。
        if (resAC = 0)
            DllCall("powrprof.dll\PowerWriteACValueIndex", "Ptr", 0, "Ptr", curBuf, "Ptr", subBuf, "Ptr", settingBuf, "UInt", 0)
        if (resDC = 0)
            DllCall("powrprof.dll\PowerWriteDCValueIndex", "Ptr", 0, "Ptr", curBuf, "Ptr", subBuf, "Ptr", settingBuf, "UInt", 0)
        return "error"
    }

    ; PowerWrite*ValueIndex はスキーム設定を書き換えるだけで、アクティブなスキームへの
    ; 反映にはPowerSetActiveSchemeの呼び出しが必要(書いただけでは即時反映されない)。
    return SetActiveScheme(cur) ? "fixed" : "error"
}

; ジャーナルがあれば通常の Deactivate() で元のプランに復元する。
; ジャーナルが無い/壊れている場合は FallbackRestoreLidSleep() に委ねる。
RunCleanup() {
    st := ReadState()
    if (st != "" && !st.corrupt) {
        if Deactivate() {
            MsgBox("win-05410-n: Power plan restored.", "win-05410-n - cleanup", "Iconi")
            return
        }
    }

    switch FallbackRestoreLidSleep() {
        case "already_ok":
            MsgBox("win-05410-n: The current power plan is fine (lid-close = enabled). Nothing to do.", "win-05410-n - cleanup", "Iconi")
        case "fixed":
            MsgBox("win-05410-n: Restored the lid-close action to Sleep (default). The original plan name can't be recovered, but closing the lid will sleep normally.", "win-05410-n - cleanup", "Iconi")
        case "not_owned":
            MsgBox("win-05410-n: The current plan has lid-close disabled, but it can't be confirmed as created by win-05410-n (you may have set it intentionally, so it was left unchanged). Check via Settings -> Power & sleep -> Additional power settings.", "win-05410-n - cleanup", "Icon!")
        default:
            MsgBox("win-05410-n: Could not read or restore the active power plan. Check via Settings -> Power & sleep.", "win-05410-n - cleanup", "IconX")
    }
}

; =========================================================================
; 起動時の自己修復
; =========================================================================

; 戻り値: 0(待機中扱い) / 1(抑止中扱い、次Tickで自動リトライ含む)
StartupSelfHeal() {
    try {
        st := ReadState()
        if (st = "")
            return 0

        if st.corrupt {
            try FileMove(stateFile, stateFile ".corrupt-" A_Now, 1)
            ; ジャーナルが壊れていても、現在アクティブなプランが自分の一時プランだと
            ; 確認できれば(蓋閉じ=0 かつ 表示名マーカー一致)、放置せず自動で復旧を試みる。
            switch FallbackRestoreLidSleep() {
                case "fixed":
                    TrayTip("win-05410-n: The previous state file was corrupt, but the lid-close action was auto-recovered to Sleep (default).", "win-05410-n - Warning")
                case "not_owned":
                    TrayTip("win-05410-n: The previous state file was corrupt. The current power plan is not eligible for auto-recovery. Please check it manually (or run `win-05410-n.ahk /cleanup`).", "win-05410-n - Warning")
                default:
                    TrayTip("win-05410-n: The previous state file was corrupt and has been set aside. Please check the power plan manually (or run `win-05410-n.ahk /cleanup`).", "win-05410-n - Warning")
            }
            return 0
        }

        cur := GetActiveSchemeGuid()
        if (cur != st.temp) {
            CleanupScheme(st.temp)
            DeleteStateFile()
            return 0
        }

        if GetKeyState("CapsLock", "T") {
            ; 再起動を挟んでも Caps ON のままだった → 抑止状態を再開
            DllCall("SetThreadExecutionState", "UInt", awake)
            return 1
        }

        if Deactivate()
            return 0

        TrayTip("win-05410-n: Could not restore the previous power plan. Retrying automatically.", "win-05410-n - Warning")
        return 1  ; last=1 にしておき、次Tickの通常リトライ経路(last=1&&!on)に任せる
    } catch as e {
        TrayTip("win-05410-n: An error occurred during startup (" e.Message ").", "win-05410-n - Error")
        return 0
    }
}

; =========================================================================
; メインループ
; =========================================================================

; last はOnMessage登録より前に初期化する。登録直後〜StartupSelfHeal()完了までの間に
; メッセージが届いた場合でも、未初期化のglobalを読まないようにするため。
last := 0

blackoutGui := CreateBlackoutGui()
OnMessage(0x007E, OnDisplayChange)  ; WM_DISPLAYCHANGE: モニター構成変更時にオーバーレイのサイズを追従させる

lidNotifyHandle := RegisterLidNotification()
if (lidNotifyHandle = 0)
    TrayTip("win-05410-n: Failed to register lid open/close events. Only sleep suppression is active; the blackout overlay won't follow lid events.", "win-05410-n - Warning")
else
    OnMessage(WM_POWERBROADCAST, OnPowerBroadcast)

last := StartupSelfHeal()
UpdateTip(last)
SetTimer(Tick, 1000)
Tick()  ; SetTimerの初回発火(最大1秒後)を待たず、起動直後の状態を即座に評価する
; SetupStartupMenu() は初回起動時にブロッキングなYesNo MsgBoxを出すため、必ず SetTimer/Tick の
; 後に呼ぶ。先に呼ぶと、ユーザーがダイアログに答えるまで Tick が始まらず(ダイアログが別モニタ/背後
; だと気づかれず)、Caps Lock に無反応で「止まった」ように見えてしまう。MsgBox はモーダルでも
; メッセージポンプを回すので、この位置なら表示中もタイマーは動きCapsLockに反応する。
SetupStartupMenu()

Tick() {
    global last, retryCount, MAX_RETRY, lastLidState, lastActivateBlocked

    try {
        ; サーキットブレーカー: 連続失敗が上限に達したら、電源プラン復元を1回試みてから安全に停止する。
        ; 各後片付けステップを個別のtryで囲み、1ステップの例外が他のステップ(特にShowFatal/ExitApp)を
        ; 止めないようにする。
        if (retryCount >= MAX_RETRY) {
            SetTimer(Tick, 0)
            restored := false
            try restored := Deactivate()
            try DllCall("SetThreadExecutionState", "UInt", normal)
            try SetCapsLockState("Off")
            try HideBlackout()
            last := 0  ; ShowFatalのMsgBox待機中もOnPowerBroadcastがオーバーレイを追従させないようにする
            msg := restored
                ? "win-05410-n: Stopped for safety after repeated errors. The power plan has been restored."
                : "win-05410-n: Stopped for safety after repeated errors. Please check the power plan manually (taskbar power icon, or `win-05410-n.ahk /cleanup`)."
            ShowFatal(msg)
            ; サーキットブレーカー発動後はタイマーが止まった無反応なトレイアイコンを残さない
            ExitApp()
        }

        on := GetKeyState("CapsLock", "T")

        if (last = 1 && !on) {
            if Deactivate() {
                DllCall("SetThreadExecutionState", "UInt", normal)
                HideBlackout()
                last := 0
                UpdateTip(0)
                ClearShown()
            } else {
                retryCount += 1
                ShowOnce("win-05410-n: Failed to restore the power plan. Retrying automatically. You can also restore it manually from the taskbar power icon.")
            }
            return
        }

        if (last = 1 && on) {
            ; 抑止中でも外部要因(手動プラン切替・OEMユーティリティ)でアクティブプランが
            ; ジャーナルのtemp_guidと乖離し得る。ES_SYSTEM_REQUIREDは蓋閉じスリープを防げないため、
            ; 乖離を検出せずトレイ「抑止中」表示のままにすると、蓋を閉じた瞬間に無警告でスリープする。
            st := ReadState()
            if (st = "" || st.corrupt || GetActiveSchemeGuid() != st.temp) {
                ; last:=0で表示を戻すだけだと、外部切替で使われなくなった旧tempプランと
                ; ジャーナルの後片付け(CleanupScheme/DeleteStateFile)が行われず孤児化する。
                ; Deactivate()はこの状況(cur!=st.temp)を含め既に正しく後片付けするので、
                ; 戻り値に関わらずここで一度呼んで委ねる。
                Deactivate()
                DllCall("SetThreadExecutionState", "UInt", normal)
                HideBlackout()
                last := 0
                UpdateTip(0)
                ShowOnce("win-05410-n: The power plan was changed externally, so suppression was released. Toggle Caps Lock again to re-enable.", false)
                return
            }

            bat := GetBatteryInfo()
            if ShouldEmergencyStop(bat) {
                ok := Deactivate()
                DllCall("SetThreadExecutionState", "UInt", normal)
                SetCapsLockState("Off")
                HideBlackout()
                if ok {
                    last := 0
                    UpdateTip(0)
                    ClearShown()
                    TrySuspend()
                } else {
                    retryCount += 1
                    ShowOnce("win-05410-n: " BatteryReasonText(bat) "; tried to stop but power-plan restore failed. Please check manually.")
                }
            }
            return
        }

        if (last = 0 && on) {
            bat := GetBatteryInfo()
            if ShouldEmergencyStop(bat) {
                SetCapsLockState("Off")
                ShowOnce("win-05410-n: " BatteryReasonText(bat) "; did not enable.", false)
                return
            }
            if Activate() {
                last := 1
                UpdateTip(1)
                ClearShown()
                ; 蓋が既に閉じた状態でCaps ONされた場合、次のOnPowerBroadcastを待たずに
                ; 有効化した瞬間に黒画面を反映する。
                if (lastLidState = 0)
                    ShowBlackout()
            } else if !lastActivateBlocked {
                ; lastActivateBlocked=true(現在プランが既に蓋閉じ無効化・ユーザー設定の可能性)は
                ; 再試行しても解消しない構造的な状態なので、サーキットブレーカーを誤発動させない。
                ; Activate()側で既に警告表示済みのため、ここでは重ねて表示・カウントしない。
                retryCount += 1
                ShowOnce("win-05410-n: Failed to enable. Retrying automatically.")
            }
            return
        }

        ; last = 0 && !on: 何もしない
    } catch as e {
        ; 例外発生時も retryCount を必ず加算する(加算漏れは無制限リトライ=孤児プラン増殖につながる)
        retryCount += 1
        ShowOnce("win-05410-n: An unexpected error occurred (" e.Message ").")
    }
}

ExitHandler(*) {
    global lidNotifyHandle, blackoutGui
    ; 各後片付けステップを個別のtryで囲み、1ステップの失敗が他ステップを止めないようにする
    try DllCall("SetThreadExecutionState", "UInt", 0x80000000)
    try Deactivate()
    try blackoutGui.Destroy()
    try {
        if lidNotifyHandle
            DllCall("UnregisterPowerSettingNotification", "Ptr", lidNotifyHandle)
    }
}
