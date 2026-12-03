"""A company's Word contract template, filled in with a contract's details."""
import io

from docx import Document
from fastapi.testclient import TestClient

from test_bid_submissions import close, compare, open_bids, sent, submit  # noqa: F401
from test_bids import lines, mail, org, pm, token, vendor  # noqa: F401
from test_contract_templates import PDF, upload
from test_contracts import awarded, create, curl, edit
from test_roles_permissions import add_member, headers

from app.main import app

api = TestClient(app)


def template() -> bytes:
    doc = Document()
    doc.sections[0].header.paragraphs[0].text = "Project: {{project_name}}"
    doc.add_paragraph("Agreement {{contract_number}} ({{contract_type}}) between {{organization_name}} and {{vendor_name}}")
    split = doc.add_paragraph()                       # Word often splits what was typed into runs
    split.add_run("Retention {{reten").bold = True
    split.add_run("tion_rate}}, paid in {{payment_terms_days}} days. {{unknown_thing}}")
    doc.add_paragraph("Scope: {{scope}}")
    doc.add_paragraph("{{lines}}")
    table = doc.add_table(rows=1, cols=2)
    table.rows[0].cells[0].text = "Contract sum"
    table.rows[0].cells[1].text = "{{amount}}"
    doc.add_paragraph("Starts {{start_date}}. Vendor contact: {{vendor_contact}}")
    doc.add_paragraph("Warranty {{warranty_months}} months. Delay: {{delay_penalty}} a day.")
    out = io.BytesIO()
    doc.save(out)
    return out.getvalue()


def filled(org, client, contract_id, template_id):
    return api.get(curl(org, f"/{contract_id}/templates/{template_id}/filled"), headers=headers(client))


def test_a_word_template_filled_in(service, org, pm, lines, sent):
    big, small = lines
    pid, v = awarded(service, org, pm, lines, sent)
    c = create(org, pm.client, pid).json()
    assert edit(org, pm.client, c["id"], scope="Wire floors 1-4\nInclude lighting", start_date="2026-12-01").status_code == 200
    word = upload(org.client, name="Standard", data=template(), file_name="standard.docx").json()
    pdf = upload(org.client, name="Signed form", data=PDF, file_name="form.pdf").json()

    got = filled(org, pm.client, c["id"], word["id"])
    assert got.status_code == 200, got.text
    assert got.headers["content-type"].startswith("application/vnd.openxmlformats-officedocument.wordprocessingml")
    assert f'{c["contract_number"]} Standard.docx' in got.headers["content-disposition"]
    doc = Document(io.BytesIO(got.content))
    text = "\n".join(p.text for p in doc.paragraphs)
    assert f"Agreement {c['contract_number']} (Subcontract) between" in text and v["company_name"] in text
    assert "Retention 10%, paid in 30 days. {{unknown_thing}}" in text           # unknown ones stay as written
    assert doc.paragraphs[1].runs[0].bold                                          # the first run's formatting stays
    assert "Scope: Wire floors 1-4\nInclude lighting" in text
    assert "Starts Dec 1, 2026. Vendor contact: Ann" in text
    assert "Warranty 12 months. Delay:  a day." in text                            # no penalty by default
    assert "{{lines}}" not in text
    header = doc.sections[0].header.paragraphs[0].text
    assert header.startswith("Project: ") and len(header) > len("Project: ") and "{{" not in header
    rows = [[cell.text for cell in row.cells] for t in doc.tables for row in t.rows]
    assert ["Contract sum", "1,500.00 USD"] in rows
    assert ["Budget line", "Amount"] in rows and ["Total", "1,500.00 USD"] in rows
    assert any(r[1] == "900.00 USD" and r[0] != "Total" for r in rows)

    assert filled(org, pm.client, c["id"], pdf["id"]).status_code == 422         # a PDF is downloaded as it is
    assert filled(org, add_member(service, org.org_id, "project_manager").client, c["id"], word["id"]).status_code == 404
    names = [x["name"] for x in api.get("/contract-templates/placeholders", headers=headers(pm.client)).json()]
    assert {"vendor_name", "amount", "lines", "retention_rate"} <= set(names)
