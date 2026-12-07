import Foundation

let profileID = UUID()
let package = "com.example.app"
let launch = "paneo://launch?package=com.example.app"
precondition(AndroidAppLaunch.parse(URL(string: launch)!) == .init(package: package, profileID: nil))
let profileField = "&profile=" + profileID.uuidString.lowercased()
let bound = launch + profileField
precondition(AndroidAppLaunch.parse(URL(string: bound)!) == .init(package: package, profileID: profileID))
let oldLaunch = "phoneplus://launch?package=com.example.app"
for invalid in [launch + "&extra=1", launch + "&profile=no", bound + "&extra=1", bound + "#foo",
                bound + "&profile=" + UUID().uuidString, oldLaunch, oldLaunch + profileField,
                "other://launch?package=com.example.app"] {
    precondition(AndroidAppLaunch.parse(URL(string: invalid)!) == nil, invalid)
}
let screenLaunch = "paneo://mirror?profile="
let screenID = profileID.uuidString.lowercased()
precondition(ProjectionLaunch.parse(URL(string: screenLaunch + screenID)!) == .screen(profileID))
precondition(ProjectionLaunch.parse(URL(string: bound)!) == .app(.init(package: package, profileID: profileID)))
precondition(ProjectionLaunch.parse(URL(string: launch)!) == .app(.init(package: package, profileID: nil)))
let notif = "paneo://notification?package=com.example.app"
precondition(ProjectionLaunch.parse(URL(string: notif)!) == .notification(.init(package: package, profileID: nil)))
precondition(ProjectionLaunch.parse(URL(string: notif + profileField)!) == .notification(.init(package: package, profileID: profileID)))
for invalid in [screenLaunch, screenLaunch + "no", screenLaunch + screenID + "&package=" + package,
                screenLaunch + screenID + "#fragment", screenLaunch + screenID + profileField,
                notif + "&extra=1", notif + "&profile=no"] {
    precondition(ProjectionLaunch.parse(URL(string: invalid)!) == nil, invalid)
}

let listing = "List of devices attached\r\nABC device usb:2-1 model:Pixel_8 transport_id:4\r\n192.0.2.7:5555 device transport_id:7\r\n"
let devices = Device.parseADBListing(listing)!
precondition(devices == [
    Device(serial: "ABC", state: "device", model: "Pixel-8", usbPath: "2-1", transportID: "4"),
    Device(serial: "192.0.2.7:5555", state: "device", transportID: "7"),
])
precondition(devices[0].isUSB && devices[1].isWireless)

// Android notification event log parsing
let enqueueLine = "1700000001.123  1234  5678 I notification_enqueue: [10234,5678,com.tencent.mm,42,NULL,0,Notification(channel=msg flags=0x10),0]"
let enqueueEvent = AndroidNotificationEvent.parse(enqueueLine)
precondition(enqueueEvent == .init(kind: .enqueue, package: "com.tencent.mm", flags: 0x10))
precondition(enqueueEvent?.shouldTriggerRefresh == true)

let ongoingEvent = AndroidNotificationEvent.parse("I/notification_enqueue( 1000): [1000,1000,com.spotify.music,1,NULL,0,Notification(flags=0x42),0]")
precondition(ongoingEvent?.shouldTriggerRefresh == false)

let sysEvent = AndroidNotificationEvent.parse("I/notification_enqueue( 1000): [1000,1000,com.android.systemui,9,NULL,0,Notification(flags=0x10),0]")
precondition(sysEvent?.shouldTriggerRefresh == false)

let cancelEvent = AndroidNotificationEvent.parse("I/notification_cancel( 1000): [10234,5678,com.tencent.mm,42,NULL,0,0,0,8,NULL]")
precondition(cancelEvent == .init(kind: .cancel, package: "com.tencent.mm", flags: nil))
precondition(cancelEvent?.shouldTriggerRefresh == true)
precondition(AndroidNotificationEvent.parse("I/am_proc_start: [0,123,1000,com.example]") == nil)

// Android dumpsys notification --noredact parsing
let longBody = String(repeating: "这是一条非常长的测试消息", count: 25)
let sampleDump = """
Current Notification Manager state:
  Notification List:
    NotificationRecord(0x1111: pkg=com.tencent.mm user=UserHandle{0} id=42 tag=null importance=4 key=0|com.tencent.mm|42|null|10234: Notification(channel=msg pri=1 flags=0x10))
      uid=10234 userId=0
      postTime=1700000100000
      groupKey=0|com.tencent.mm|g:chat|10234
      extras={
        android.title=String (张三)
        android.conversationTitle=SpannableString (项目讨论群)
        android.text=String (第一行内容
第二行内容)
      }
    NotificationRecord(0x2222: pkg=com.tencent.mm user=UserHandle{0} id=1 tag=null importance=4 key=0|com.tencent.mm|1|null|10234: Notification(channel=msg pri=0 flags=0x210))
      uid=10234 userId=0
      postTime=1700000100000
      groupKey=0|com.tencent.mm|g:chat|10234
      extras={
        android.title=String (微信)
        android.text=String (2 条新消息)
      }
    NotificationRecord(0x3333: pkg=com.example.mail user=UserHandle{0} id=7 tag=inbox importance=3 key=0|com.example.mail|7|inbox|10235: Notification(channel=mail flags=0x10))
      postTime=1700000200000
      extras={
        android.title=String (周报提醒)
        android.bigText=String (\(longBody))
      }
    NotificationRecord(0x4444: pkg=com.example.ongoing user=UserHandle{0} id=2 tag=null importance=3 key=0|com.example.ongoing|2|null|10236: Notification(channel=bg flags=0x42))
      extras={
        android.title=String (正在运行)
        android.text=String (后台服务)
      }
    NotificationRecord(0x5555: pkg=com.example.silent user=UserHandle{0} id=3 tag=null importance=2 key=0|com.example.silent|3|null|10237: Notification(channel=low flags=0x10))
      extras={
        android.title=String (低优先级)
        android.text=String (不应提醒)
      }
    NotificationRecord(0x6666: pkg=com.example.otp user=UserHandle{0} id=9 tag=null importance=4 key=0|com.example.otp|9|null|10238: Notification(channel=sms flags=0x10))
      postTime=1700000300000
      extras={
        android.title=String [length=4]
        android.text=String [length=18]
      }
  mArchive:
    NotificationRecord(0x9999: pkg=com.example.archived user=UserHandle{0} id=99 tag=null importance=4 key=0|com.example.archived|99|null|10299: Notification(flags=0x10))
      extras={
        android.title=String (历史通知)
        android.text=String (不应解析)
      }
"""

let parsedRecords = AndroidNotificationDumpParser.parse(sampleDump)
precondition(parsedRecords.count == 6, "Expected 6 records before mArchive, got \(parsedRecords.count)")
precondition(!parsedRecords.contains { $0.package == "com.example.archived" })

let eligible = AndroidNotificationTracker.filterEligible(parsedRecords)
precondition(eligible.map(\.package) == ["com.tencent.mm", "com.example.mail", "com.example.otp"],
             "Unexpected eligible packages: \(eligible.map(\.package))")
precondition(eligible[0].displayTitle == "项目讨论群 · 张三")
precondition(eligible[0].displayBody == "第一行内容 第二行内容")
precondition(eligible[1].displayBody?.count == 180 && eligible[1].displayBody?.hasSuffix("…") == true)
precondition(eligible[2].isRedacted && eligible[2].displayTitle == nil && eligible[2].displayBody == nil)

// Tracker baseline, incremental delivery, content update, and removal
let tracker = AndroidNotificationTracker(profileID: profileID)
tracker.applyBaseline([parsedRecords[0]])
let noChange = tracker.reconcile([parsedRecords[0]])
precondition(noChange.deliver.isEmpty && noChange.removeIdentifiers.isEmpty)

let arrived = tracker.reconcile([parsedRecords[0], parsedRecords[2]])
precondition(arrived.deliver.count == 1 && arrived.deliver[0].package == "com.example.mail")
precondition(arrived.removeIdentifiers.isEmpty)
let mailID = arrived.deliver[0].identifier

let updatedMailDump = """
  Notification List:
    NotificationRecord(0x3333: pkg=com.example.mail user=UserHandle{0} id=7 tag=inbox importance=3 key=0|com.example.mail|7|inbox|10235: Notification(channel=mail flags=0x10))
      postTime=1700000250000
      extras={
        android.title=String (周报提醒)
        android.text=String (已更新的新内容)
      }
"""
let updatedMail = AndroidNotificationDumpParser.parse(updatedMailDump)[0]
let updatedDiff = tracker.reconcile([parsedRecords[0], updatedMail])
precondition(updatedDiff.deliver.count == 1 && updatedDiff.deliver[0].identifier == mailID)
precondition(updatedDiff.deliver[0].body == "已更新的新内容")
precondition(updatedDiff.removeIdentifiers.isEmpty)

let removedDiff = tracker.reconcile([])
precondition(removedDiff.deliver.isEmpty)
precondition(removedDiff.removeIdentifiers == [mailID], "Only delivered alerts should be removed, not untouched baseline alerts")

// Non-dotted OEM/app custom extras following android.text must not bleed into body text,
// while unindented multiline body lines containing `=` must stay intact.
let mijiaDump = """
  Notification List:
    NotificationRecord(0x7777: pkg=com.xiaomi.smarthome user=UserHandle{0} id=18 tag=null importance=4 key=0|com.xiaomi.smarthome|18|null|10299: Notification(channel=alert flags=0x10))
      postTime=1700000400000
      extras={
        android.title=String (17:28 妈妈使用人脸开锁)
        android.text=String (【小米智能门锁-玄关-理想星光】)
        sysUserId=Integer (0)
        click_report=Integer (1)
        customPlain=raw_value
      }
    NotificationRecord(0x7778: pkg=com.tencent.mm user=UserHandle{0} id=19 tag=null importance=4 key=0|com.tencent.mm|19|null|10300: Notification(channel=msg flags=0x10))
      postTime=1700000400001
      extras={
        android.title=String (测试群)
        android.text=String (公式如下
a=1
b=2)
        extra_flag=Boolean (true)
      }
"""
let mijiaRecords = AndroidNotificationDumpParser.parse(mijiaDump)
precondition(mijiaRecords.count == 2)
precondition(mijiaRecords[0].displayTitle == "17:28 妈妈使用人脸开锁")
precondition(mijiaRecords[0].displayBody == "【小米智能门锁-玄关-理想星光】",
             "Unexpected mijia body: \(mijiaRecords[0].displayBody ?? "nil")")
precondition(mijiaRecords[1].displayBody == "公式如下 a=1 b=2",
             "Unexpected multiline body: \(mijiaRecords[1].displayBody ?? "nil")")

// Android CallBridge wire events
precondition(AndroidCallBridgeEvent.parse("READY\tpush") == .ready(push: true))
precondition(AndroidCallBridgeEvent.parse("READY\tcontrol") == .ready(push: false))
precondition(AndroidCallBridgeEvent.parse("STATE\t1\t+8613800138000") == .state(rawState: 1, number: "+8613800138000"))
precondition(AndroidCallBridgeEvent.parse("STATE\t0\t") == .state(rawState: 0, number: nil))
precondition(AndroidCallBridgeEvent.parse("STATE\t1\t*****") == .state(rawState: 1, number: nil))
precondition(AndroidCallBridgeEvent.parse("RESULT\t42\tok\taccepted") == .result(id: "42", ok: true, detail: "accepted"))
precondition(AndroidCallBridgeEvent.parse("RESULT\t43\terr\tSecurityException") == .result(id: "43", ok: false, detail: "SecurityException"))

// Dual-SIM dumpsys telephony.registry parsing
let dualSimRinging = """
  Phone Id=0
    mCallState=0
    mRingingCallState=0
    mForegroundCallState=0
    mBackgroundCallState=0
    mCallIncomingNumber=
  Phone Id=1
    mCallState=1
    mRingingCallState=5
    mForegroundCallState=0
    mBackgroundCallState=0
    mCallIncomingNumber=13800138000
"""
let regRinging = AndroidTelephonyRegistrySnapshot.parse(dualSimRinging)
precondition(regRinging.slots.count == 2)
precondition(regRinging.phase == .incoming)
precondition(regRinging.number == "13800138000")

let dualSimDialing = """
  Phone Id=0
    mCallState=2
    mRingingCallState=0
    mForegroundCallState=3
    mBackgroundCallState=0
    mCallIncomingNumber=
  Phone Id=1
    mCallState=0
    mRingingCallState=0
    mForegroundCallState=0
    mBackgroundCallState=0
    mCallIncomingNumber=
"""
let regDialing = AndroidTelephonyRegistrySnapshot.parse(dualSimDialing)
precondition(regDialing.phase == .dialing)

let dualSimActive = """
  Phone Id=0
    mCallState=2
    mRingingCallState=0
    mForegroundCallState=1
    mBackgroundCallState=0
    mCallIncomingNumber=
"""
precondition(AndroidTelephonyRegistrySnapshot.parse(dualSimActive).phase == .active)

// dumpsys telecom parsing
let telecomRingingDump = """
CallsManager:
  mCalls:
    [Call id=TC@1, state=RINGING, tpac=ComponentInfo{com.android.phone/com.android.services.telephony.TelephonyConnectionService}, handle=tel:*****]
  mCallAudioManager:
    All calls:
"""
let telecomRinging = AndroidTelecomSnapshot.parse(telecomRingingDump)
precondition(telecomRinging.phase == .incoming && telecomRinging.number == nil && telecomRinging.hasCalls)

let telecomDialingDump = """
CallsManager:
  mCalls:
    [Call id=TC@2, state=DIALING, handle=tel:10086]
  mCallAudioManager:
"""
let telecomDialing = AndroidTelecomSnapshot.parse(telecomDialingDump)
precondition(telecomDialing.phase == .dialing && telecomDialing.number == "10086")

// Call notification extraction (must keep ongoing category=call notifications)
let callNotifDump = """
  Notification List:
    NotificationRecord(0x8888: pkg=com.android.incallui user=UserHandle{0} id=1 tag=null importance=4 key=0|com.android.incallui|1|null|1000: Notification(channel=call category=call flags=0x2))
      postTime=1700000500000
      extras={
        android.title=String (李四)
        android.text=String (上海 联通 · 来电)
      }
"""
let callNotifRecords = AndroidNotificationDumpParser.parse(callNotifDump)
precondition(callNotifRecords.count == 1 && callNotifRecords[0].isCallCategory)
let callNotifInfo = AndroidCallNotificationInfo.extract(from: callNotifRecords)
precondition(callNotifInfo == .init(package: "com.android.incallui", title: "李四", subtitle: "上海 联通 · 来电"))

// Call state machine lifecycle: incoming -> active (keeps caller & number) -> idle
let sm = AndroidCallStateMachine()
let t0 = Date(timeIntervalSince1970: 1000)
let t1 = Date(timeIntervalSince1970: 1005)
let t2 = Date(timeIntervalSince1970: 1020)

let sIncoming = sm.applyBridgeState(rawState: 1, number: "13800138000", now: t0)
precondition(sIncoming?.phase == .incoming && sIncoming?.displayName == "13800138000" && sIncoming?.connectedAt == nil)

let sEnriched = sm.applyDetailedSnapshot(registry: regRinging, telecom: telecomRinging, notification: callNotifInfo, now: t0)
precondition(sEnriched?.phase == .incoming && sEnriched?.displayName == "李四" && sEnriched?.subtitle == "上海 联通 · 来电" && sEnriched?.number == "13800138000")

let sAnswered = sm.applyBridgeState(rawState: 2, number: nil, now: t1)
precondition(sAnswered?.phase == .active && sAnswered?.displayName == "李四" && sAnswered?.number == "13800138000" && sAnswered?.connectedAt == t1)

let sStillActive = sm.applyDetailedSnapshot(registry: AndroidTelephonyRegistrySnapshot.parse(dualSimActive), telecom: nil, notification: nil, now: t2)
precondition(sStillActive?.phase == .active && sStillActive?.connectedAt == t1 && sStillActive?.displayName == "李四")

let sEnded = sm.applyBridgeState(rawState: 0, number: nil, now: t2)
precondition(sEnded == nil && sm.snapshot == nil)

// Outgoing call lifecycle: idle -> dialing -> active -> idle
let sDialing = sm.applyBridgeState(rawState: 2, number: nil, now: t0)
precondition(sDialing?.phase == .dialing && sDialing?.connectedAt == nil)
let sDialingDetail = sm.applyDetailedSnapshot(registry: regDialing, telecom: telecomDialing, notification: nil, now: t0)
precondition(sDialingDetail?.phase == .dialing && sDialingDetail?.displayName == "10086" && sDialingDetail?.connectedAt == nil)
let sOutgoingActive = sm.applyDetailedSnapshot(registry: AndroidTelephonyRegistrySnapshot.parse(dualSimActive), telecom: nil, notification: nil, now: t1)
precondition(sOutgoingActive?.phase == .active && sOutgoingActive?.connectedAt == t1 && sOutgoingActive?.displayName == "10086")
precondition(sm.applyDetailedSnapshot(registry: .init(slots: []), telecom: .empty, notification: nil, now: t2) == nil)
precondition(AndroidCallFormatting.formatDuration(65) == "01:05")
precondition(AndroidCallFormatting.formatDuration(3661) == "1:01:01")
precondition(AndroidCallNotificationInfo.shouldSuppressForwardedNotification(package: "com.android.incallui", category: nil, callActive: false))
precondition(AndroidCallNotificationInfo.shouldSuppressForwardedNotification(package: "com.samsung.android.incallui", category: nil, callActive: true))
precondition(AndroidCallNotificationInfo.shouldSuppressForwardedNotification(package: "com.google.android.dialer", category: nil, callActive: true))
precondition(!AndroidCallNotificationInfo.shouldSuppressForwardedNotification(package: "com.google.android.dialer", category: nil, callActive: false))
precondition(!AndroidCallNotificationInfo.shouldSuppressForwardedNotification(package: "com.tencent.mm", category: nil, callActive: true))

// Android battery dumpsys parsing
let fullPluggedDump = """
Current Battery Service state:
  AC powered: true
  USB powered: false
  Wireless powered: false
  Dock powered: false
  status: 5
  health: 2
  present: true
  level: 100
  scale: 100
"""
let fullPlugged = AndroidBattery.parse(fullPluggedDump)
precondition(fullPlugged == AndroidBattery(level: 100, state: .full, isPlugged: true))
precondition(fullPlugged?.symbolName == "battery.100.bolt" && fullPlugged?.isLow == false)

let chargingDump = """
Current Battery Service state:
  AC powered: false
  USB powered: true
  status: 2
  present: true
  level: 42
  scale: 100
"""
let charging = AndroidBattery.parse(chargingDump)
precondition(charging == AndroidBattery(level: 42, state: .charging, isPlugged: true))
precondition(charging?.isCharging == true && charging?.symbolName == "battery.100.bolt")

let lowDischargingDump = """
Current Battery Service state:
  AC powered: false
  USB powered: false
  status: 3
  present: true
  level: 15
  scale: 100
"""
let lowDischarging = AndroidBattery.parse(lowDischargingDump)
precondition(lowDischarging == AndroidBattery(level: 15, state: .discharging, isPlugged: false))
precondition(lowDischarging?.isLow == true && lowDischarging?.symbolName == "battery.25")

let scaledDump = "  level: 3\n  scale: 4\n  status: 3\n"
precondition(AndroidBattery.parse(scaledDump) == AndroidBattery(level: 75, state: .discharging, isPlugged: false))
precondition(AndroidBattery.parse("  present: false\n  level: 50\n  scale: 100\n") == nil)
precondition(AndroidBattery.parse("  level: -1\n  scale: 100\n") == nil)
precondition(AndroidBattery.parse("Current Battery Service state:\n") == nil)

// Android SmsBridge wire events
precondition(AndroidSmsBridgeEvent.parse("READY\tpush") == .ready(push: true))
precondition(AndroidSmsBridgeEvent.parse("READY\tunavailable") == .ready(push: false))
precondition(AndroidSmsBridgeEvent.parse("CHANGE\tcontent://sms/inbox/42") == .change(uri: "content://sms/inbox/42"))
precondition(AndroidSmsBridgeEvent.parse("CHANGE\t") == .change(uri: nil))
precondition(AndroidSmsBridgeEvent.parse("UNKNOWN\tfoo") == nil)

// Android content://sms/inbox query parsing (including multiline bodies, commas, `=`, permission denials)
let smsQueryOutput = """
PANEO_NOW=1700000500000
Row: 0 _id=101, address=10690000, date=1700000495000, body=【阿里云】验证码：482910，5分钟内有效，请勿泄露。
Row: 1 _id=102, address=+8610086, date=1700000498000, body=第一行，包含逗号, 和=号
第二行：您的动态验证码是 739104
"""
guard case .messages(let parsedNow, let parsedSms) = AndroidSmsQueryParser.parse(smsQueryOutput) else {
    preconditionFailure("Expected parsed SMS messages")
}
precondition(parsedNow == 1700000500000)
precondition(parsedSms.count == 2)
precondition(parsedSms[0].id == 101 && parsedSms[0].address == "10690000" && parsedSms[0].body.contains("482910"))
precondition(parsedSms[1].id == 102 && parsedSms[1].body == "第一行，包含逗号, 和=号\n第二行：您的动态验证码是 739104")

guard case .messages(let emptyNow, let emptyMsgs) = AndroidSmsQueryParser.parse("PANEO_NOW=1700000600000\nNo result found.\n") else {
    preconditionFailure("Expected empty SMS messages")
}
precondition(emptyNow == 1700000600000 && emptyMsgs.isEmpty)

let deniedOutput = "PANEO_NOW=1700000600000\nError while accessing provider:sms\njava.lang.SecurityException: Permission Denial: reading com.android.providers.telephony.SmsProvider requires android.permission.READ_SMS\n"
guard case .permissionDenied = AndroidSmsQueryParser.parse(deniedOutput) else {
    preconditionFailure("Expected permissionDenied for READ_SMS denial")
}

// Local verification code extraction (Chinese, English, WebOTP, Google G-, spaced/hyphenated, alphanumeric, traps)
let smsCases: [(body: String, expectedCode: String?, expectedTag: String?)] = [
    ("【阿里云】验证码123456，您正在登录，5分钟内有效，请勿泄露给他人。", "123456", "阿里云"),
    ("【腾讯科技】您的验证码为：654321，有效期5分钟。", "654321", "腾讯科技"),
    ("[招商银行] 您尾号6789的信用卡正在消费128.50元，验证码：882910，切勿告知他人。", "882910", "招商银行"),
    ("【美团】123456（登录验证码，请完成验证），如非本人操作，请忽略本短信。", "123456", "美团"),
    ("【12306】验证码: 738291 (铁路12306)，有效期10分钟。", "738291", "12306"),
    ("【银行】您于2026年12月07日19:50申请转账，动态密码：394812，序号1234。", "394812", "银行"),
    ("【京东】尊敬的用户，您本次操作的动态验证码为9283，请在3分钟内使用。", "9283", "京东"),
    ("【某平台】您的注册验证码是：A7K9M2，10分钟内有效。", "A7K9M2", "某平台"),
    ("【Apple】您的 Apple 账户代码为：492817。请勿与任何人共享。", "492817", "Apple"),
    ("Your Google verification code is G-123456", "123456", nil),
    ("Your OpenAI verification code is: 847291. Valid for 10 minutes.", "847291", nil),
    ("123456 is your Instagram code. Don't share it.", "123456", nil),
    ("Use 948271 as your Microsoft account security code.", "948271", nil),
    ("GitHub: 482910 is your authentication code.\n@github.com #482910", "482910", nil),
    ("Enter code 839-201 to verify your sign-in.", "839201", nil),
    ("您的验证码为 123 456，请勿泄露。", "123456", nil),
    // Non-OTP & false-positive traps -> must return nil so full SMS text is copied instead
    ("【中国移动】您本月已使用流量1234MB，剩余5678MB，详询10086。", nil, "中国移动"),
    ("【招商银行】您尾号8888的储蓄卡12月7日收入人民币5000.00元，余额12345.67元。", nil, "招商银行"),
    ("【快递】您的快递已到达菜鸟驿站，联系电话13800138000。", nil, "快递"),
    ("【会议提醒】请于14:30参加2026年度总结会议，房间号8012。", nil, "会议提醒"),
    ("Use promo code 2026 to get 50% off your order!", nil, nil),
    ("【银行】您的动态验证码将在稍后发送，如有疑问请致电95588。", nil, "银行"),
]
for (idx, item) in smsCases.enumerated() {
    let msg = AndroidSmsMessage(id: Int64(idx), address: "10690000", dateMs: 1700000500000, body: item.body, source: .inbox)
    let capture = AndroidSmsCodeExtractor.extract(from: msg)
    precondition(capture.code == item.expectedCode,
                 "Case \(idx) failed: expected \(item.expectedCode ?? "nil"), got \(capture.code ?? "nil") for \(item.body)")
    precondition(capture.senderTag == item.expectedTag,
                 "Case \(idx) tag failed: expected \(item.expectedTag ?? "nil"), got \(capture.senderTag ?? "nil")")
    precondition(capture.copiedText == (item.expectedCode ?? item.body))
}

// SMS notification fallback extraction & package detection
precondition(AndroidSmsNotificationExtractor.isSmsPackage("com.google.android.apps.messaging"))
precondition(AndroidSmsNotificationExtractor.isSmsPackage("com.android.mms"))
precondition(AndroidSmsNotificationExtractor.isSmsPackage("com.samsung.android.messaging"))
precondition(!AndroidSmsNotificationExtractor.isSmsPackage("com.tencent.mm"))

let smsNotifDump = """
  Notification List:
    NotificationRecord(0x1111: pkg=com.android.mms user=UserHandle{0} id=10 tag=null importance=4 key=0|com.android.mms|10|null|10050: Notification(channel=sms flags=0x10))
      postTime=1700000550000
      extras={
        android.title=String (10690000)
        android.bigText=String (【阿里云】验证码：556677，5分钟内有效。)
      }
    NotificationRecord(0x2222: pkg=com.tencent.mm user=UserHandle{0} id=11 tag=null importance=4 key=0|com.tencent.mm|11|null|10051: Notification(channel=msg flags=0x10))
      postTime=1700000550001
      extras={
        android.title=String (好友)
        android.text=String (验证码 111222)
      }
"""
let smsNotifRecords = AndroidNotificationDumpParser.parse(smsNotifDump)
let extractedNotifSms = AndroidSmsNotificationExtractor.extractMessages(from: smsNotifRecords, nowMs: 1700000550000)
precondition(extractedNotifSms.count == 1 && extractedNotifSms[0].message.address == "10690000")
precondition(AndroidSmsCodeExtractor.extract(from: extractedNotifSms[0].message).code == "556677")

// AndroidSmsTracker deduplication (baseline suppresses old SMS, new SMS emitted once, cross-source dedup)
let smsTracker = AndroidSmsTracker()
let oldMsg = AndroidSmsMessage(id: 10, address: "1069", dateMs: 1700000490000, body: "【旧短信】验证码 111111", source: .inbox)
smsTracker.applyInboxBaseline(deviceNowMs: 1700000500000, messages: [oldMsg])
precondition(smsTracker.ingestInboxMessages([oldMsg], deviceNowMs: 1700000501000).isEmpty)

let newMsg = AndroidSmsMessage(id: 11, address: "1069", dateMs: 1700000502000, body: "【阿里云】验证码：556677，5分钟内有效。", source: .inbox)
let firstDeliver = smsTracker.ingestInboxMessages([oldMsg, newMsg], deviceNowMs: 1700000503000)
precondition(firstDeliver == [newMsg])
precondition(smsTracker.ingestInboxMessages([oldMsg, newMsg], deviceNowMs: 1700000504000).isEmpty)

// Notification fallback sees the exact same SMS body within 30s -> must deduplicate!
smsTracker.applyNotificationBaseline([], nowMs: 1700000500000)
precondition(smsTracker.ingestNotifications(smsNotifRecords, nowMs: 1700000505000).isEmpty)

// A brand-new notification SMS with different body must be emitted in notification fallback mode.
let freshSmsNotifDump = """
  Notification List:
    NotificationRecord(0x1112: pkg=com.android.mms user=UserHandle{0} id=12 tag=null importance=4 key=0|com.android.mms|12|null|10050: Notification(channel=sms flags=0x10))
      postTime=1700000560000
      extras={
        android.title=String (10690001)
        android.text=String (【顺丰】您的包裹已放至丰巢柜，请及时查收。)
      }
"""
let freshNotifDeliver = smsTracker.ingestNotifications(AndroidNotificationDumpParser.parse(freshSmsNotifDump), nowMs: 1700000560000)
precondition(freshNotifDeliver.count == 1 && AndroidSmsCodeExtractor.extract(from: freshNotifDeliver[0]).code == nil)

print("Shared ADB listing, projection URL, Android notification, call, battery, and SMS tests passed.")
