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

print("Shared ADB listing, projection URL, and Android notification tests passed.")
