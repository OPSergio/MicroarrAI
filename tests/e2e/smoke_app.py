"""End-to-end smoke test of the running app with the bundled food-allergy example.

    pip install playwright && playwright install chromium
    Rscript -e 'shiny::runApp(port = 4848)'          # in another terminal
    python tests/e2e/smoke_app.py http://127.0.0.1:4848 [--chrome] [--headed]

Walks the whole pipeline as a user would and stops at the first thing that no
longer works, saying which. Exit code 0 means every check passed. It complements
tests/testthat (the computations); this one guards the wiring of the interface.
"""
import sys, re, tempfile, os
from playwright.sync_api import sync_playwright

URL = next((a for a in sys.argv[1:] if a.startswith("http")), "http://127.0.0.1:4848")
CHECKS = []


def check(name, ok, detail=""):
    CHECKS.append(name)
    print(("PASS " if ok else "FAIL ") + name + (f"  ({detail})" if detail else ""), flush=True)
    if not ok:
        raise SystemExit(1)


def idle(pg, t=600_000):
    pg.wait_for_timeout(400)
    pg.wait_for_function("!document.documentElement.classList.contains('shiny-busy')", timeout=t)
    pg.wait_for_timeout(600)


def nav(pg, tab):
    pg.evaluate("(t) => metisNav(t, document.querySelector(`a.metis-link[data-tab='${t}']`))", tab)
    pg.wait_for_function(f"document.querySelector('.tab-pane.active').getAttribute('data-value')=='{tab}'", timeout=60_000)
    idle(pg)


def selectize(pg, id, value):
    pg.evaluate("([id, v]) => document.getElementById(id).selectize.setValue(v)", [id, value]); idle(pg)


def text(pg, sel):
    return pg.evaluate(f"(document.querySelector('{sel}') || {{}}).innerText || ''")


with sync_playwright() as p:
    browser = p.chromium.launch(channel="chrome" if "--chrome" in sys.argv else None, headless="--headed" not in sys.argv)
    pg = browser.new_page(viewport={"width": 1440, "height": 900}, accept_downloads=True)
    errors = []
    pg.on("pageerror", lambda e: errors.append(str(e)))
    pg.route("**/landing/**", lambda r: r.fulfill(body="<html></html>", content_type="text/html"))   # heavy 3D intro
    pg.goto(URL)
    pg.wait_for_function("window.Shiny && Shiny.shinyapp && Shiny.shinyapp.isConnected()", timeout=60_000); idle(pg)
    check("app connects", True)

    # Preprocessing
    nav(pg, "Preprocess")
    pg.click("#process_button"); idle(pg)
    check("Start without files is refused, not silent", "Cannot start" in pg.inner_text("#shiny-notification-panel") if pg.query_selector("#shiny-notification-panel") else False)
    pg.click("#preprocess-sidebar-toggle"); pg.wait_for_timeout(700)
    selectize(pg, "example_dataset", "food_allergy")
    pg.click("#load_example"); idle(pg)
    pg.click("#preprocess-sidebar-toggle"); pg.wait_for_timeout(500)
    check("default channel labels IgG4 / IgE", pg.input_value("#ch_label_1") == "IgG4" and pg.input_value("#ch_label_2") == "IgE",
          pg.input_value("#ch_label_1") + "/" + pg.input_value("#ch_label_2"))
    opts = pg.evaluate("Object.keys(document.getElementById('positive_controls').selectize.options)")
    check("no unnamed analyte", "" not in opts and "PBS_1X" in opts)
    selectize(pg, "negative_controls", ["PBS_1X"])
    selectize(pg, "positive_controls", [k for k in opts if k.startswith("aIg") or k == "empty"])
    pg.check("#enable_inter_norm"); idle(pg)
    pg.click("#process_button"); idle(pg)
    check("clinical column picker", len(pg.query_selector_all("#clinical_columns input")) == 5)
    pg.click("#finish_preprocess"); idle(pg)

    # Quality control
    nav(pg, "Quality Control"); pg.wait_for_timeout(1500)
    check("QC scorecard drawn", pg.query_selector("#qc_heatmap svg") is not None)

    # Peptide finder
    nav(pg, "Peptide finder")
    check("summary charts drawn", pg.query_selector("#isotype_donut svg") is not None and pg.query_selector("#expression_dist_plot svg") is not None)
    pg.click("#run_analysis_1"); idle(pg); pg.wait_for_timeout(1500)
    check("ROC curve drawn with AUC", "AUC" in text(pg, "#rocs_plot"))
    pg.evaluate("document.querySelector('#ml_select_peptides').scrollIntoView()")
    pg.click("#ml_select_peptides"); idle(pg); pg.click("#ml_send_to_tab"); idle(pg)

    # Machine learning
    nav(pg, "Machine Learning")
    for m in ["ml_use_c50", "ml_use_rf", "ml_use_pca"]:
        pg.check(f"#{m}")
    for m in ["ml_use_svm", "ml_use_xgboost"]:
        pg.uncheck(f"#{m}")
    idle(pg)
    clin = pg.evaluate("(document.getElementById('ml_clinical_predictors') || {}).selectize?.getValue() || []")
    check("clinical predictors offered", "Total_IgE_kUL" in clin, ",".join(clin))
    pg.click("#ml_run_pipeline"); idle(pg, 1_800_000); pg.wait_for_timeout(3000)
    val = text(pg, "#ml_validation_summary")
    check("models scored on the independent test set", bool(re.search(r"C5\.0\s+[01]\.\d\d \[", val)) and "Random Forest" in val)
    cons = text(pg, "#consensus_biomarkers_list")
    check("consensus biomarkers found", bool(re.search(r"Ig[A-Z0-9]*_p_\d+", cons)), cons[:80])
    check("clinical biomarker in the consensus", "Total_IgE_kUL" in cons)
    check("PCA 2D and 3D drawn", pg.query_selector("#PCA_2d svg") is not None and pg.query_selector("#d3_PCA canvas") is not None)
    btns = text(pg, "#d3_PCA .mai-3d-ctl")
    check("3D ellipsoids and separating plane available", "ellipsoids" in btns and "Separating plane" in btns and "Auto-rotate" not in btns)
    pg.evaluate("document.querySelector('#ml_send_biomarkers_to_viz').scrollIntoView()")
    pg.click("#ml_send_biomarkers_to_viz"); idle(pg)

    # Protein
    nav(pg, "Protein Visualization")
    pg.click("#protein-sidebar-toggle"); pg.wait_for_timeout(700)
    selectize(pg, "protein_name", "Arah2"); pg.click("#protein_load"); idle(pg); pg.wait_for_timeout(8000)
    pg.click("#protein-sidebar-toggle"); pg.wait_for_timeout(800)
    check("protein sequence map drawn", pg.query_selector("#pv-2d svg") is not None)

    # Report
    pg.click("#metis-report-btn"); pg.wait_for_selector("#report_pdf", timeout=30_000); pg.wait_for_timeout(800)
    tmp = tempfile.mkdtemp()
    with pg.expect_download(timeout=300_000) as d:
        pg.click("#report_pdf")
    f = os.path.join(tmp, "report.pdf"); d.value.save_as(f)
    check("PDF report downloads", open(f, "rb").read(4) == b"%PDF")
    with pg.expect_download(timeout=300_000) as d:
        pg.click("#results_xlsx")
    f = os.path.join(tmp, "results.xlsx"); d.value.save_as(f)
    check("Excel workbook downloads", open(f, "rb").read(2) == b"PK")

    check("no JavaScript errors", not errors, "; ".join(errors)[:200])
    browser.close()
print(f"\nAll {len(CHECKS)} checks passed.")
