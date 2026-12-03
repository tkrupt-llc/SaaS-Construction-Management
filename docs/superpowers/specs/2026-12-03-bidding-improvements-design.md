# Bidding improvements

Agreed with the user on 2026-12-03, after comparing our bids-to-contract flow with Procore, Autodesk (BuildingConnected), Buildertrend and JobTread. Northspyre publishes little about bidding.

## In
1. **Next step** banner on each bid package: what to do now (invite, answer questions, open bids, recommend an award, wait for approval, create the contract, get it signed), with a link to the right tab. The Contracts tab lists **Awaiting contract**: awarded packages with no live contract, each with Create contract.
2. **Questions** (Procore, Buildertrend): an invited vendor asks through their bid link while bidding is open (up to 10 waiting at once). The package's creator is emailed. The team answers on the package's Questions tab, once per question; the answer is emailed to every invited vendor with a fresh link, without the asker's name. Vendors see every answered question and their own waiting ones. The Bids page shows questions waiting.
3. **Addenda** (Procore, Autodesk): while bidding is open, the team issues an addendum with a one-line title, optional details and up to 5 files. It is numbered per package (ADD-001, ADD-002…) and every invited vendor is emailed. Vendors see the addenda and their files. The deadline is moved separately if needed. Reuses the original schema's empty `bid_package_addenda` table.
4. **Reminders** (Procore, Autodesk): once the deadline is within 48 hours, each invited vendor without a bid gets one reminder, if their last email is at least a day old. A later deadline allows another. Sent by the email worker every 15 minutes.
5. **Export to Excel**: the comparison downloads as a CSV file (lines, totals, tax, start, exclusions, notes, submitted).

## Out
Leveling adjustments (plugs), package templates, prequalification, splitting a package, will-bid/won't-bid, vendors acknowledging addenda, editing an answer, the team posting a question of its own.
