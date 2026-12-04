# Publishable keys

When you need a key, how to get one, and where to keep it.

PoolKit runs without a key, so you can build and test first. An app in production needs a publishable key. Keys are free up to 100,000 monthly active devices; see [pricing](https://pool.day/sdk/pricing).

A publishable key ships inside your app, so it is not a secret: anyone with your app can read it. It tells PoolKit which app and team it belongs to, and so which team's monthly active devices an install counts toward.

## When you need one

| Use | Key |
| --- | --- |
| Building, testing, evaluating, publishing your source | Not needed |
| Running the `pool` command-line tool for yourself or your team | Not needed |
| An app other people use, including betas and customer pilots | Needed |
| A server, or offline and air-gapped use | A custom agreement: licensing@pool.day |

The [Terms](https://pool.day/sdk/terms) define these exactly.

## Get a key

1. Sign in at [platform.pool.day](https://platform.pool.day) with Google, GitHub, Hugging Face or your email. Invite your colleagues to your team there, so every key of your company sits in one team.
2. Open **Publishable keys** and choose **New publishable key**. Give it a name, a target and your app's bundle identifier.
3. Choose **Create key**. Keys start with `pool_pk_` and are shown only once, so copy it then.

Lost a key? Create a new one. To revoke one, choose **Revoke** next to it on the Publishable keys page.

Older keys start with `pk_live_`. They keep working; there is no need to replace them.

## What a key looks like

A key is `pool_pk_`, then 32 letters and digits, then a 6-character checksum: 46 characters in all, such as `pool_pk_0123456789ABCDEFGHIJKLMNOPQRSTUV1ggZdL`. The checksum lets a key that was cut short or mistyped be refused at once.

## Keep it out of source control

The key is not a secret, but keep it in your build settings rather than your code, for example in a git-ignored `Secrets.xcconfig`:

```text
POOLKIT_PUBLISHABLE_KEY = pool_pk_…
```

Include it from your app's committed xcconfig with `#include? "Secrets.xcconfig"`, so a fresh clone builds without it. Then add `PoolKitPublishableKey` with the value `$(POOLKIT_PUBLISHABLE_KEY)` to your app's Info.plist, and hand it to PoolKit:

```swift
config.publishableKey = Bundle.main.object(forInfoDictionaryKey: "PoolKitPublishableKey") as? String
```

PoolKit skips the check in Debug builds, the Simulator and unit tests. A UI test that launches a Release build on a device is real use to PoolKit: its first index or search there sends the check. Run those without the key, or each test device counts.

## What the check found

`await photos.licenseStatus` says what the License Check knows, without sending anything. It never changes what PoolKit does.

| Status | Meaning |
|---|---|
| `.waiting` | Not confirmed yet. The next index or search after the check is due sends it. |
| `.licensed(plan, month:)` | The server licensed this install for that month (UTC). |
| `.refused(.malformedKey)` | The key is not in the format above. It was never sent. |
| `.refused(.invalidKey)` | The server does not know the key, or it was revoked. Nothing more is sent with it. |
| `.refused(.wrongApp)` | The key belongs to another app. Nothing more is sent with it. |
| `.off(reason)` | This process never sends: no key, a Debug build, the Simulator, tests, a process that is not an app bundle, or an app identifier the server does not accept. |

A command-line tool without a bundle identifier of its own (no embedded Info.plist) checks only when you name its app with `config.appID`; one with its own bundle identifier checks only when its main bundle is an `.app`, under that bundle's identifier. The server takes an app identifier of letters, digits, dots and dashes that starts with a letter or digit, at most 155 characters. PoolKit never sends one it would refuse: the status is `.off(.invalidAppID)`, and PoolKit logs it once per process.
