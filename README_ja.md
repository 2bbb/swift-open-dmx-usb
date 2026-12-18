# OpenDMXUSB

[English](README.md)

macOSのSwiftアプリから [ENTTEC Open DMX USB（70303）](https://cdn.enttec.com/pdf/assets/70303/70303_OPEN_DMX_USB_DATASHEET.pdf) を通じてDMXを512チャンネル送信します。値を一度設定すると、バックグラウンドで送信を続けます。1チャンネルずつの変更、連続する複数チャンネルの一括更新、設定値を保持したままの全消灯に対応しています。

シリアル送信の設計はMax用の [bbb.opendmxusb](https://github.com/bbb-max-externals/bbb.opendmxusb) を参考にしました。Maxのインストールは不要です。

## 動作環境

- Swift 5.9以降、macOS 13以降
- 仮想シリアルポート `/dev/cu.*` として認識されるOpen DMX USB

送信専用です。DMX USB PROとRDMには対応していません。

## インストール

Xcodeではパッケージの依存先として `https://github.com/2bbb/swift-open-dmx-usb.git` を追加し、**OpenDMXUSB** ライブラリを選択します。

Swift Packageから使う場合は、パッケージの `dependencies` 配列に次の項目を追加します。

```swift
.package(url: "https://github.com/2bbb/swift-open-dmx-usb.git", from: "0.2.0")
```

利用側ターゲットの `dependencies` 配列には次の項目を追加します。

```swift
.product(name: "OpenDMXUSB", package: "swift-open-dmx-usb")
```

## 使い方

`try OpenDMXUSB.availablePorts()` でポートを列挙します。他の機器も含まれるので、シリアル番号や抜き差しで対象を特定してください。他のアプリで同じポートを使用している場合は先に閉じます。

次の例はチャンネル1〜3にRGBを割り当てた場合です。送信中は `Lighting` のインスタンスを保持してください。機器が接続されると送信が始まります。初期状態で未設定のチャンネルはすべて0です。

```swift
import OpenDMXUSB

final class Lighting {
    let dmx = OpenDMXUSB()

    func start(port: String) throws {
        try dmx.set([32, 0, 0], startingAt: 1)
        dmx.onStatusChange = { status in print(status) }
        try dmx.open(port: port, framesPerSecond: 40, autoReconnect: true)
    }

    func update(green: UInt8) throws {
        try dmx.set(channel: 2, value: green)
    }

    func stop() throws {
        try dmx.close(blackout: true)
    }
}
```

## 送信時の動作

- チャンネル番号は1〜512、値は `UInt8`（0〜255）です。配列全体が範囲に収まらない場合、値を変更せずにエラーを返します。
- `dmx.blackout = true` で全チャンネルに0を送り続けます。`false` に戻すと、暗転中の変更を含む最新の設定値に復帰します。
- `try dmx.close()` は送信中のフレームが終わるのを待ってポートを閉じます。`blackout: true` を指定すると最後に全チャンネルが0のフレームを1回送ります。再度開くと設定値と暗転状態を引き継ぎます。開閉は同期処理のため、リアルタイム処理のコールバック内での呼び出しは避けてください。

250,000 baud、8N2で、BREAK、MAB、開始コード0、512チャンネル分のデータを送ります。設定範囲は1〜44 fps、既定は40 fpsです。実際の送信頻度はUSBの遅延やOSのスケジューリングの影響を受けます。

## 自動再接続

`autoReconnect: true` は、機器を特定済みの `/dev/cu.usbserial-<シリアル番号>` で使用します。毎回、指定パス、FTDIのUSB ID `0403:6001`、USBシリアル番号の一致を確認します。別の命名方式では手動接続を使用してください。FTDIのIDだけではDMX機器を特定できません。

- 未接続、使用中、機器不一致の場合、`open` は接続待ちの状態で戻ります。0.5秒、1秒、2秒、以後5秒間隔で再試行します。送信中の切断も同じ間隔で再試行します。スリープを検出した場合は次の送信前にポートを開き直します。
- 復帰直後から切断中の変更を含む最新値を送ります。暗転状態で復帰させるには接続前か接続待ちの間に `dmx.blackout = true` を設定します。終了時に全ゼロを送る操作はこの設定を変更しません。
- `close()` で再試行を取り消します。`close(blackout: true)` で最後の全ゼロを送れない場合も再試行を停止し、エラーを返します。別のポートへ切り替える前に一度閉じます。
- `dmx.onStatusChange` は別の直列キューで状態変化を順に通知します。UI更新はメインアクターで行ってください。状態を網羅するswitchには `.connecting` と `.reconnecting` を追加します。`.transmitting` は初回フレームのホスト側送信処理が完了したことを示します。再試行中や `.failed` 時は `dmx.lastError` で原因を確認できます。送信成功時か明示的に閉じたときにクリアされます。
- 既定の `autoReconnect: false` では失敗後に `open` を呼び直します。ログは `log show --last 5m --predicate 'subsystem == "OpenDMXUSB"'` で確認できます。

## 検証

`swift test` はアダプターなしで実行できます。擬似端末でフレームの内容、連続送信、暗転、切断と再接続を確認します。

スリープ復帰は時刻差を模擬し、停止後の再試行キャンセルも確認しています。実機での抜き差しとスリープ復帰は未確認です。

0.1.0の実機試験ではチャンネル1〜30の値を変化させ、受信側への到達を確認しました。電気的なタイミングと実際のフレームレートは未計測です。

## 依存関係とライセンス

外部パッケージは不要です。AppleのSDK利用条件が適用される [macOS SDK](https://developer.apple.com/macos/) を使用し、シリアル通信速度の設定には小さなCヘッダーを使っています。テストにはXCTestを使用します。

[MITライセンス](LICENSE) © 2026 2bit
