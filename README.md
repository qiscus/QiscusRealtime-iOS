# [QiscusRealtime](https://github.com/qiscus/QiscusRealtime-iOS) - Messaging and Chat Core API for iOS
[Qiscus](https://qiscus.com) Enable custom in-app messaging in your Mobile App and Web using Qiscus Chat SDK and Messaging API

[![Platform](https://img.shields.io/badge/platform-iOS-orange.svg)](https://github.com/qiscus/QiscusRealtime-iOS)
[![Languages](https://img.shields.io/badge/language-Objective--C%20%7C%20Swift-orange.svg)](https://github.com/qiscus)
[![CocoaPods](https://img.shields.io/badge/pod-v3.0.109-green.svg)](https://github.com/qiscus/QiscusRealtime-iOS)


## Requirements

- iOS 13.0+ (raised from 10.0: the Phoenix transport uses `URLSessionWebSocketTask`)
- minimum Xcode 11.4.1
- Swift 5

## Dependency

- CocoaMQTT

## Features

- [x] Config Realtime Server. 
- [x] Connect with username and qiscus token.
- [x] Publish typing and online status.
- [x] Subscribe(receive) new comment, online status, typing, deliverd and read comment.
- [x] [Complete Documentation](https://qiscusrealtime.firebaseapp.com)

## Phoenix transport

Besides MQTT, QiscusRealtime can receive realtime events from the qismo-realtime gateway over Phoenix Channels (serializer v2.0.0, websocket only, no extra dependency). The MQTT path is unchanged; `QiscusPhoenix` is a separate client and delivers events through the existing `QiscusRealtimeDelegate`.

```swift
let mode = QiscusRealtimeTransportMode.from(config.transport)        // .mqtt (default), .both, .phoenix
guard QiscusRealtimeTransportMode.isValidRealtimeURL(config.realtimeURL) else { /* stay on MQTT */ }

let phoenix = QiscusPhoenix(
    socketURL: URL(string: "wss://<host>/socket/websocket")!,       // token and vsn=2.0.0 are appended
    userEmail: "user@example.com",                                   // own typing/read/delivered events are ignored
    socketTokenProvider: { completion in /* fetch a FRESH one-time socket token */ completion(.success(token)) },
    roomTokenProvider: { roomId, completion in /* fetch a room token */ completion(.success(token)) })
phoenix.delegate = phoenixEvents             // QiscusRealtimeDelegate: messages, status, typing, connectionState.
                                             // Use a delegate of its own, not the one of the MQTT client: Phoenix
                                             // reports connectionState / disconnect(withError:) on every attempt,
                                             // and an MQTT delegate would react with MQTT retries.
phoenix.phoenixDelegate = self               // QiscusPhoenixDelegate: sync, resync, transport changed, fallback
phoenix.connect()
_ = phoenix.joinRoom(roomId: "123")          // false when 200 rooms are already wanted
_ = phoenix.publishTyping(roomId: "123", isTyping: true)   // throttled, false if the room is not joined
```

- A socket token is one-time: the provider is called for every connect and reconnect attempt, on the client's internal queue. Call `completion` exactly once and do the network work asynchronously.
- `phoenixUserChannelJoined()` is called after every (re)join of `user:me`: run the SDK sync there. `phoenixResyncRequested()` means the same after the gateway pushed `resync` (the client first waits a random 0...`jitter_ms`, read from the event's inner JSON string). `phoenixTransportChanged(transport:)` comes after a random 0...5 s wait: reload the config.
- Reconnect uses exponential backoff (1 s, x2, cap 60 s, with jitter) and a heartbeat every 30 s. The backoff starts over only after the connection stayed up 30 s. A websocket that neither opens nor fails within 20 s is abandoned and retried.
- If the first `user:me` join does not succeed after 3 consecutive attempts, `phoenixDidFallback(reason:)` is called once and the client stops: fall back to MQTT. After the first successful join it never falls back. Set `allowsFallback = false` when there is no MQTT to fall back to (app on `phoenix`): the client then keeps reconnecting instead.
- A room the server leaves (`room_left`) or closes is forgotten until `joinRoom` is called again. A refused join is not retried in a loop: it is retried on the next reconnect or `joinRoom`.
- Presence (`u/<id>/s`) and custom room events are not delivered over Phoenix.
- The gateway must not receive an `Origin` header; the client does not send one.

## Component Libraries

In order to keep QiscusRealtime focused specifically on realtime event implementation, additional libraries have been create by the [Qiscus IOS] (https://qiscus.com).

* [QiscusCore](https://github.com/qiscus) - Chat Core API, All chat functionality already on there.
* [QiscusUI](https://github.com/qiscus) - An chat component library, make it easy to custom your chat UI.
* [Qiscus](https://github.com/qiscus) - An chat sdk with complete feature, simple, easy to integrate.


## Installation

[CocoaPods](https://cocoapods.org) is a dependency manager for Cocoa projects. You can install it with the following command:

```bash
$ gem install cocoapods
```

To integrate QiscusRealtime into your Xcode project using CocoaPods, specify it in your `Podfile`:

```ruby
source 'https://github.com/CocoaPods/Specs.git'
platform :ios, '13.0'
use_frameworks!

target '<Your Target Name>' do
    pod 'QiscusRealtime'
end
```

Then, run the following command:

```bash
$ pod install
```

[Carthage](https://github.com/Carthage/Carthage) is a decentralized dependency manager that builds your dependencies and provides you with binary frameworks. To integrate MultichannelWidget into your Xcode project using Carthage, specify it in your Cartfile:

```bash
$ github "qiscus/QiscusRealtime-iOS" "carthage-support"
```

### Security Disclosure

If you believe you have identified a security vulnerability with QiscusRealtime, you should report it as soon as possible via email to juang@qiscus.co. Please do not post it to a public issue.


## FAQ

### When we use Qiscus

intead Qiscus?

QiscusCore is lite version chat sdk, if you wan't to build your own chat ui best option is use QiscusCore. But, if you need in App chat quickly use Qiscus Chat SDK(build in UI and simple configuration). please visit [Qiscus](https://github.com/qiscus/qiscus-chat-sdk-ios-sample) to use qiscus chat sdk.


