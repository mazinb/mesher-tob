# Contributing to Mesher Tob

Start from main and keep platform-specific changes easy to review. For a change to the gateway protocol, replay handling or artifacts, include matching cases for Swift and Kotlin or explain why one platform differs.

Run the portable checks and both native jobs described in the README. For changes to sign-in, test a secure gateway, an explicitly accepted LAN gateway, a rejected cleartext address, a cancelled browser callback and sign-out during refresh. For browser changes, test a disposable account and dummy form data. Verify that closing the sheet, rejecting a step and switching chats cancel pending actions.

Include OS version, build number, reproduction steps and expected behavior with reports. Remove tokens, query strings, private hostnames, chat text and payment information. Report suspected credential exposure privately to the maintainer.
