"""Task 10.2: the printable project report and the Excel exports."""
import io
from datetime import date

from fastapi.testclient import TestClient
from openpyxl import load_workbook

from conftest import _make_tenant
from test_approval_engine import decide
from test_bid_submissions import sent  # noqa: F401
from test_bids import lines, org, pm  # noqa: F401
from test_contract_milestones import signed
from test_contract_vendor_link import contract_mail, link_token
from test_contracts import detail
from test_dashboards import dashboard
from test_invoices import vendor_invoice
from test_payments import pay
from test_roles_permissions import headers

from app.main import app

api = TestClient(app)


def report(org, client, **period):
    return api.get(f"/projects/{org.project_id}/report", headers=headers(client), params=period)


def workbook(path, client):
    got = api.get(path, headers=headers(client))
    assert got.status_code == 200, got.text
    assert got.headers["content-type"].startswith("application/vnd.openxmlformats")
    return load_workbook(io.BytesIO(got.content))


def test_the_report_adds_up(service, org, pm, lines, sent):
    big, small = lines
    c, v = signed(service, org, pm, lines, sent)                         # 900 + 600 committed
    token = link_token(contract_mail(org, v))
    assert vendor_invoice(token, {big["id"]: 450, small["id"]: 150}).status_code == 201
    inv = detail(org, pm.client, c["id"])["invoices"][0]
    decide(org.client, inv["run_id"], "approved")
    assert pay(org.client, inv["id"], 300).status_code == 201

    today = date.today().isoformat()
    r = report(org, pm.client, start="2026-12-01", end=today)            # the invoice is dated 1 December
    assert r.status_code == 200, r.text
    r = r.json()
    assert r["money"]["forecast"] == dashboard(org, pm.client)["forecast"] == 1600
    assert r["project"]["name"] and r["organization"] and r["currency"]
    assert sorted(b["budget"] for b in r["budget"]) == [500, 1000]
    assert sum(b["committed"] for b in r["budget"]) == 1500
    (k,) = r["contracts"]
    assert (k["value"], k["billed"], k["paid"], k["percent_billed"]) == (1500, 600, 300, 40)
    (i,) = r["invoices"]
    assert (i["gross"], i["paid"]) == (600, 300)
    assert [p["amount"] for p in r["payments"]] == [300]

    # An earlier period: no invoices or payments in it, but the budget and contracts stay.
    old = report(org, pm.client, start="2000-01-01", end="2000-01-31").json()
    assert (old["invoices"], old["payments"], old["changes"]) == ([], [], [])
    assert len(old["budget"]) == 2 and len(old["contracts"]) == 1

    assert report(org, pm.client, start=today, end="2000-01-01").status_code == 422

    # The Excel export: one sheet per part, everything regardless of dates.
    wb = workbook(f"/projects/{org.project_id}/export.xlsx", pm.client)
    assert wb.sheetnames == ["Summary", "Budget", "Contracts", "Changes", "Invoices", "Payments"]
    budget_rows = list(wb["Budget"].iter_rows(min_row=2, values_only=True))
    assert len(budget_rows) == 3                                         # two lines and the total
    assert budget_rows[-1][0] == "Total" and budget_rows[-1][4] == 1500  # the budget column
    assert list(wb["Payments"].iter_rows(min_row=2, values_only=True))[0][4] == 300

    # The portfolio export lists the project.
    wb = workbook("/portfolio/export.xlsx", pm.client)
    names = [row[0] for row in wb["Portfolio"].iter_rows(min_row=2, values_only=True)]
    assert r["project"]["name"] in names
    headings = [c.value for c in wb["Portfolio"][1]]
    assert headings[-4:] == ["In review", "Overdue", "Pending changes", "Late tasks"]

    # The file is named after the project.
    got = api.get(f"/projects/{org.project_id}/export.xlsx", headers=headers(pm.client))
    first_word = "".join(ch if ch.isalnum() else " " for ch in r["project"]["name"]).split()[0]
    assert f'filename="{first_word}' in got.headers["content-disposition"]


def test_other_organizations_get_nothing(service, org, pm, lines):
    other = _make_tenant(service, "rx")
    assert report(org, other.client).status_code == 404
    assert api.get(f"/projects/{org.project_id}/export.xlsx", headers=headers(other.client)).status_code == 404
    wb = workbook("/portfolio/export.xlsx", other.client)
    names = [row[0] for row in wb["Portfolio"].iter_rows(min_row=2, values_only=True)]
    project = service.table("projects").select("name").eq("id", org.project_id).execute().data[0]["name"]
    assert project not in names


def test_an_approved_budget_change_reports_on_its_decision_date(service, org, pm):
    from test_budget_changes import approved, ask
    from test_budgets import decide as decide_budget
    big, small = approved(org, pm)
    row = ask(org, pm.client, funding="line", from_line_id=big["id"], to_line_id=small["id"], amount=200).json()[0]
    decide_budget(org, row["run_id"])
    stored = service.table("budget_changes").select("decided_at").eq("id", row["id"]).execute().data[0]
    assert stored["decided_at"]
    today = date.today().isoformat()
    (c,) = report(org, pm.client, start=today, end=today).json()["changes"]
    assert (c["kind"], c["number"], c["amount"], c["date"]) == ("Budget change", "#1", 200, today)

    # Touching the row later does not move it to another period.
    service.table("budget_changes").update({"updated_at": "2030-01-01T00:00:00Z"}).eq("id", row["id"]).execute()
    assert len(report(org, pm.client, start=today, end=today).json()["changes"]) == 1
