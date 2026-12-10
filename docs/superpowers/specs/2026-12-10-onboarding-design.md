# Onboarding for new companies (option C)

Chosen by the user on 2026-12-10.

## What it does
1. **Company type.** Sign-up asks "What does your company do?": Developer, General contractor or Both. It can be changed in Settings → Organization. Existing companies are Both, so nothing changes for them.
   - *Contractor:* Opportunities leaves the menu; the project form asks for the client and hides General contractor; starter cost codes are trades; General contracting is the first project type and the land types are off.
   - *Developer:* the project form hides Client; the General contracting project type is off.
   - Cost codes and project types change only while the company has no projects, and cost codes only while they are still the starter list.
2. **Setup wizard.** On first login, anyone who manages the organization gets five steps: company, cost codes, vendors, team, first project. Every step can be skipped, and "Finish later" closes it for good.
3. **Vendor import** from Excel or CSV, with a preview. A vendor already on the list is skipped, never changed. Rows with the same company name become one vendor with several contacts. A trade that is not on the list is left blank, with a note.
4. **Get started list on Home:** profile, cost codes, approval rules, vendors, team, first project. It ticks itself and can be hidden. Cost codes and approval rules tick once an Admin opens the page.

## Approaches considered
A, company type and list only; B, A plus imports; C, B plus the wizard. The user picked C.

## Calls made
- The contractor list uses plain trade names and our own numbers, because CSI MasterFormat is licensed. Its numbers never match the developer list's, so converting an opportunity fails with a clear message instead of posting to the wrong code.
- Cost code import already existed; the wizard reuses it.
- No sample project: it would leave fake data in a real account.
