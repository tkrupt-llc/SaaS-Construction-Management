"""Builds the two starter contract templates every company starts with.

Run it after changing the wording: python scripts/make_starter_templates.py
The files are plain on purpose: a short structure with the placeholders in place,
for each company's lawyer to review and replace. Not legal advice."""
from pathlib import Path

from docx import Document
from docx.shared import Pt, RGBColor

OUT = Path(__file__).resolve().parents[1] / "backend" / "app" / "starter_templates"
NOTE = ("STARTER TEMPLATE: have your lawyer review and adapt this document before using it. "
        "It is a starting point, not legal advice. Remove this note once it has been reviewed.")


def base(title: str) -> Document:
    doc = Document()
    doc.styles["Normal"].font.size = Pt(10.5)
    note = doc.add_paragraph().add_run(NOTE)
    note.bold = True
    note.font.color.rgb = RGBColor(0xB4, 0x23, 0x18)
    doc.add_heading(title, 1)
    doc.add_paragraph("Number: {{contract_number}}    Date: {{today}}")
    doc.add_paragraph("Project: {{project_name}}")
    return doc


def signatures(doc: Document, other: str) -> None:
    """The vendor signs first, then the company. /vendor_sig/ and /owner_sig/ are hidden
    (white, tiny) anchors where DocuSign places each signature box, as the original app did."""
    doc.add_heading("Signatures", 2)
    table = doc.add_table(rows=4, cols=2)
    rows = [(f"For {{{{vendor_name}}}} ({other})", "For {{organization_name}}"),
            ("Signature: ", "Signature: "),
            ("Name and title: {{vendor_contact}}", "Name and title: ________________"),
            ("Date: ____________________", "Date: ____________________")]
    for row, (left, right) in zip(table.rows, rows):
        row.cells[0].text, row.cells[1].text = left, right
    for cell, anchor in ((table.rows[1].cells[0], "/vendor_sig/"), (table.rows[1].cells[1], "/owner_sig/")):
        paragraph = cell.paragraphs[0]
        hidden = paragraph.add_run(anchor)
        hidden.font.size = Pt(1)
        hidden.font.color.rgb = RGBColor(0xFF, 0xFF, 0xFF)
        paragraph.add_run(" ____________________")


def subcontract() -> None:
    doc = base("Subcontract Agreement")
    doc.add_paragraph('This Subcontract is between {{organization_name}} ("Contractor") and {{vendor_name}}, '
                      '{{vendor_address}} ("Subcontractor"), for work on {{project_name}}.')
    for heading, text in [
        ("1. Scope of work", "Subcontractor will provide all labor, materials, equipment and supervision needed for "
                             "the following work:\n{{scope}}"),
        ("2. Contract sum", "Contractor will pay Subcontractor {{amount}} for the work, subject to changes made "
                            "by written change order. The sum is made up as follows:"),
    ]:
        doc.add_heading(heading, 2)
        doc.add_paragraph(text)
    doc.add_paragraph("{{lines}}")
    for heading, text in [
        ("3. Schedule", "Work starts on {{start_date}} and is substantially complete by {{end_date}}, unless "
                        "Contractor agrees otherwise in writing."),
        ("4. Payment", "Subcontractor invoices monthly for work completed. Contractor reviews work reported as "
                       "complete within 10 business days and tells Subcontractor of anything that is not acceptable. "
                       "Contractor pays approved invoices within {{payment_terms_days}} days. Contractor holds "
                       "{{retention_rate}} of each payment as retention and releases it after the work is complete "
                       "and accepted."),
        ("5. Conditions of payment", "With each invoice, Subcontractor gives Contractor lien waivers, in a form "
                                     "Contractor accepts, for the work and materials it covers, from Subcontractor and "
                                     "its own suppliers and subcontractors. Before final payment, Contractor may ask "
                                     "for a final release of liens. Invoices for work completed more than 120 days "
                                     "earlier need not be paid. A payment does not mean Contractor accepts defective "
                                     "work."),
        ("6. Withholding payment", "After telling Subcontractor, Contractor may hold back payment for: defective work "
                                   "not corrected; a claim against the project caused by Subcontractor; missing or "
                                   "expired certificates of insurance; damage caused by Subcontractor; unpaid "
                                   "workers or suppliers; or another breach of this Subcontract. Contractor may pay "
                                   "Subcontractor's unpaid workers and suppliers directly and deduct what it pays."),
        ("7. Changes", "No change to the scope, sum or schedule is valid unless agreed in a written change order "
                       "signed by both parties."),
        ("8. Insurance and bonds", "Before starting work and until it is complete, Subcontractor keeps in force the "
                                   "insurance and any bonds Contractor requires, and gives Contractor current "
                                   "certificates showing them."),
        ("9. Compliance and safety", "Subcontractor holds the licenses the work requires and follows applicable "
                                     "laws, codes and site safety rules."),
        ("10. Warranty", "Subcontractor warrants that the work is free of defects in materials and workmanship "
                         "for {{warranty_months}} months after completion, and will correct defects reported to it "
                         "in that time."),
        ("11. Delay", "If the work is not complete by the end date, as extended by approved change orders, "
                      "Subcontractor pays Contractor {{delay_penalty}} for each day of delay as liquidated damages. "
                      "[Your lawyer confirms the amount and any cap.]"),
        ("12. Termination", "Either party may end this Subcontract as provided by law or by the terms the parties "
                            "add here. [Your lawyer adds the termination terms.]"),
        ("13. Entire agreement", "This Subcontract, with any documents listed in it, is the whole agreement between "
                                 "the parties for this work. It binds both parties once both have signed it."),
    ]:
        doc.add_heading(heading, 2)
        doc.add_paragraph(text)
    signatures(doc, "Subcontractor")
    doc.save(OUT / "subcontract.docx")


def purchase_order() -> None:
    doc = base("Purchase Order")
    doc.add_paragraph("From: {{organization_name}}\nTo: {{vendor_name}}, {{vendor_address}}\n"
                      "Contact: {{vendor_contact}} {{vendor_email}}")
    for heading, text in [
        ("1. What is ordered", "{{scope}}"),
        ("2. Price", "Total: {{amount}}, made up as follows:"),
    ]:
        doc.add_heading(heading, 2)
        doc.add_paragraph(text)
    doc.add_paragraph("{{lines}}")
    for heading, text in [
        ("3. Delivery", "Deliver to the {{project_name}} site by {{end_date}}, or as agreed in writing."),
        ("4. Payment", "Supplier invoices on delivery. Buyer pays approved invoices within {{payment_terms_days}} "
                       "days."),
        ("5. Changes", "Changes to items, quantities, price or delivery need a written change agreed by both "
                       "parties."),
        ("6. Quality", "Goods match the order and are fit for their purpose. Buyer may return goods that do not."),
    ]:
        doc.add_heading(heading, 2)
        doc.add_paragraph(text)
    signatures(doc, "Supplier")
    doc.save(OUT / "purchase_order.docx")


if __name__ == "__main__":
    OUT.mkdir(parents=True, exist_ok=True)
    subcontract()
    purchase_order()
    print("written to", OUT)
