# Share a Guardian nearby from Cake Wallet

The [afterlife0x Cake Wallet fork](https://github.com/afterlife0x/cake_wallet/tree/main) uses Nearby Protocol for a Guardian handoff to [Cupcake](https://github.com/afterlife0x/cupcake/tree/main). Use the matching `main` checkouts and two iPhones with the reference apps installed. Work with a disposable Guardian share.

## Follow the handoff

1. In Cake Wallet, open a Guardian card and choose **Share nearby**. On the other phone, open **Offline Guardians → Receive nearby** in Cupcake.
2. After discovery, gently tap the tops of the phones together or choose **Connect without touching** when offered. Compare all five symbols side by side, in order. Select **They match** on both phones only if the entire sequence matches.
3. Follow the authentication prompts and wait for **Guardian saved successfully** in Cupcake and the custody confirmation on Cake Wallet. Reopen Cupcake and check that the entry is still there.
4. Repeat with another disposable share and cancel at the comparison screen. Check that the cancelled share does not appear in Cupcake. Start a fresh exchange to check that both phones can reconnect.

<p>
  <img src="https://github.com/afterlife0x/cake_wallet/blob/main/docs/community/16-nearby-symbols-owner.png?raw=true" width="220" alt="Cake Wallet asks the wallet owner to compare all five symbols">
  <img src="https://github.com/afterlife0x/cake_wallet/blob/main/docs/community/17-nearby-symbols-custodian.png?raw=true" width="220" alt="Cupcake shows the same sequence on the custodian's phone">
</p>

Screens from an earlier lab handoff. The [fork gallery](https://github.com/afterlife0x/cake_wallet/tree/main#nearby) includes the complete animation.

```mermaid
sequenceDiagram
    participant Cake as Cake Wallet
    participant Cupcake
    Cake->>Cupcake: Discover and connect through the iOS adapter
    Note over Cake,Cupcake: Both users compare and confirm all five symbols
    Cake->>Cupcake: Send the Guardian through the verified channel
    Cupcake->>Cupcake: Authenticate and save the Guardian
    Cupcake-->>Cake: Return the custody receipt
```

## Read the integration

| What to follow | Source |
|---|---|
| Discovery, permission prompts and the comparison screen | [Flutter and iOS adapter](https://github.com/afterlife0x/cake_wallet/tree/main/packages/cake_nearby) |
| Share handoff and custody receipt | [Guardian transfer](https://github.com/afterlife0x/cake_wallet/tree/main/packages/guardian_transfer) |
| Dart pairing and ordered messaging without a phone | [In-memory exchange](../example/exchange.dart) |

Nearby Protocol owns pairing and messaging. The app supplies the iOS transport and the five-symbol UI. Guardian transfer defines what the messages mean, and Cupcake owns the saved record.
