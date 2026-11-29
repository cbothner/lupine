# Ledger for iPhone

Open `ledger.xcodeproj` and run the `ledger` scheme on iOS 17 or later. For a physical iPhone, select your development team in **Signing & Capabilities**. The three Xcode previews use the iPhone 16 Pro’s 402 × 874-point canvas. [Income Statement](docs/iphone-16-pro.jpg) · [Journal](docs/iphone-16-pro-journal.jpg).

Tap **Open ledger folder**, then select the **ledger folder** in Files (the one containing `ledger.beancount`). Selecting the folder gives the app access to its included files. The app remembers the selection and reads and writes those files in place. To try Ledger without opening your own files, tap **Explore sample**. Sample edits are temporary.

- **Income** summarizes activity in the selected period. **Balance** shows balances as of its end, including activity before its start.
- Tap an account to filter the journal. Accounts are alphabetical and expanded unless a Fava `collapse-pattern` matches. The journal shows every posting’s full account name and signed units. Tap an entry to edit its Beancount source in the original file.
- Tap **+** to add a transaction. Add any number of postings and set each sign and currency independently. **Fill remainder** can complete one blank amount; the posting menu accepts Beancount `@` prices and `{cost}` annotations. Saving checks that the transaction balances and can be booked. The default destination is `ledger.beancount`.
- The display menu offers **Cost**, **Market**, **CAD**, and **USD**. A quote of zero is a valid market value. Amounts without a conversion path stay in their available currencies. The chart shows one currency at a time; account rows keep currencies separate. `display_precision` controls rounding without changing the source amounts.
- In **Balance → Market**, the gain basis can be **Lots** (FIFO unless the ledger specifies otherwise) or **Canadian ACB**. Use **ACB Accounts…** to confirm the taxable account scope, or declare it with `YYYY-MM-DD custom "acb-account" "Assets:Broker:Taxable"`. Canadian ACB pools each security across those accounts in CAD, using trade-date FX and any `acb-residency` / `acb-opening-value` / `acb-opening-fmv` directives. It handles transfers within the pool, splits, and recorded returns of capital. It does not rewrite lots or account for superficial losses; review before relying on it for taxes.
- Pull down to reload, or use **Ledger → Reload**. The app also reloads when it returns to the foreground. If a reload can’t read the ledger, the last report stays visible with a warning, and editing is disabled until access returns.

The app uses a native Beancount reader, not the Python runtime. It supports nested includes and globs within the selected folder, common lot booking, Beancount tolerance settings, balance assertions, pads, and price directives. It implements `implicit_prices` and `auto_open_subaccounts` natively. Other plugins and merged/average lot booking are not supported. Check **Ledger Notices** if the app flags an include or entry; unsupported entries can make reports incomplete.

Run the parser, reporting, and file-write checks with `sh scripts/check-ledger.sh`. The tests only use temporary fixtures.
