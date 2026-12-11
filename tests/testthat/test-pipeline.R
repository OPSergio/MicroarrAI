# End-to-end regression test on the bundled food-allergy example
# (www/examples/food_allergy): scan files -> normalization -> QC -> differential
# analysis -> ROC -> leak-free ML with clinical predictors -> consensus -> report.
#
# Every expectation here guards something that has broken before. If one fails,
# a feature users rely on has stopped working: fix the code, not the test.

suppressWarnings(suppressPackageStartupMessages({ library(dplyr); library(tidyr); library(caret); library(ggplot2) }))
for (f in c("server/normalization.R", "server/data_processing.R", "server/quality_control.R", "server/imputation.R",
            "server/statistical_analysis.R", "server/regression_models.R", "server/ml_rfe_helpers.R",
            "server/ml_supervised.R", "server/ml_validation.R", "server/report.R",
            "utils/colors.R", "utils/protein_utils.R", "utils/logging.R")) {
  source(file.path(repo, "R", f), encoding = "UTF-8")
}

ex <- file.path(repo, "www", "examples", "food_allergy")
files <- list_array_files(file.path(ex, "arrays"))
clinical <- read.csv(file.path(ex, "clinical.csv"))

# Built once and shared by the tests below (the steps depend on each other)
run <- local({
  analytes <- get_unique_analytes(files)
  t1 <- read_array_table(files[1])
  channels <- detect_array_channels(names(t1))$channel
  labels <- stats::setNames(default_channel_labels(channels), channels)
  pos <- grep("^aIgE_", analytes, value = TRUE)
  out <- process_microarray_batch(files, "Z-score", negative_controls = "PBS_1X", positive_controls = c(pos, "empty"),
                                  channel_labels = labels, channels = channels, return_qc = TRUE)
  data <- apply_inter_sample_normalization(out$data, method = "robust")
  list(analytes = analytes, channels = channels, labels = labels, qc_spots = out$qc, raw = data,
       pep = impute_missing(data, method = "median"),
       controls = tibble::tibble(ID = pos, dose = as.numeric(paste0("0.", sub("^[^0-9]*", "", pos)))))
})

test_that("scan files: every analyte is named and the channels follow the lab convention", {
  expect_length(files, 120)
  expect_false(any(is.na(run$analytes) | !nzchar(run$analytes)))          # 'END DATA' row is not a spot
  expect_true(all(c("PBS_1X", "empty") %in% run$analytes))
  expect_equal(unname(run$labels), c("IgG4", "IgE"))                       # channel 1 red = IgG4, 2 green = IgE
})

test_that("normalization: one row per array, isotype-prefixed peptide columns, nothing unnamed", {
  expect_equal(nrow(run$raw), 120)
  feats <- setdiff(names(run$raw), "id")
  expect_true(all(grepl("^(IgE|IgG4)_p_\\d+_", feats)))                   # no bare "IgE_" from blank IDs
  expect_equal(length(feats), 2 * 257)
  expect_setequal(discover_isotypes(feats), c("IgE", "IgG4"))
})

test_that("quality control flags exactly the arrays planted as bad", {
  q <- compute_array_quality(run$qc_spots, positive_controls = run$controls)
  v <- summarise_array_quality(grade_array_quality(q))
  bad <- unique(v$sample[v$verdict == "red"])
  expect_true(all(c("FA-058", "FA-110", "FA-055") %in% bad))
  expect_lte(length(bad), 5)
  expect_true(all(is.na(q$snr)))                                           # no S/N column in these files
})

stats <- perform_lm_differential_analysis(run$pep, clinical, target_variable = "Group", test_method = "lm")

test_that("differential analysis finds the planted epitopes", {
  expect_equal(nrow(stats), 514)
  expect_gt(sum(stats$p.adj < 0.05, na.rm = TRUE), 50)
  top <- stats$peptide[order(stats$p.adj)][1:20]
  expect_true(any(grepl("Arah2|Bosd5|Bosd9", top)))
})

test_that("the ROC of a top peptide is a monotone staircase with a CI", {
  pep <- stats$peptide[which.min(stats$p.adj)]
  d <- dplyr::inner_join(run$pep[, c("id", pep)], clinical[, c("id", "Group")], by = "id")
  roc <- calculate_roc_curve(factor(d$Group), d[[pep]])
  expect_true(all(diff(1 - roc$specificity) >= 0) && all(diff(roc$sensitivity) >= 0))
  expect_true(roc$auc_low[1] <= roc$auc[1] && roc$auc[1] <= roc$auc_high[1])
})

# ML input exactly as the app builds it: peptides before imputation + target + clinical predictors
clin_vars <- setdiff(names(clinical), c("id", "Group"))
enc <- encode_clinical(clinical, clin_vars)
ml_data <- run$raw %>% dplyr::inner_join(clinical[, c("id", "Group")], by = "id") %>%
  dplyr::inner_join(enc, by = "id") %>% dplyr::rename(target = Group) %>%
  as.data.frame() %>% tibble::column_to_rownames("id")
ml_data$target <- factor(ml_data$target)
ml_data <- ml_data[, c("target", setdiff(names(ml_data), "target"))]
forced <- setdiff(names(enc), "id")
crit <- list(method = "top_n", padj_max = 0.05, auc_min = 0.6, top_n = 15, auc_threshold = 0.7, forced = forced)
split <- split_holdout(ml_data, seed = 123)
prep <- prepare_partition(split$train, split$test, "median", crit)

ranked <- function(r) if (isTRUE(r$rfe_used)) r$selected_features else format_varimp_df(r$varimp, top_n = 30)$Feature
fits <- suppressWarnings(list(
  "C5.0" = fit_holdout(prep, "c50", use_rfe = TRUE, use_cv = TRUE),
  "Random Forest" = fit_holdout(prep, "rf", use_rfe = TRUE, use_cv = TRUE),
  "SVM" = fit_holdout(prep, "svm", use_rfe = TRUE, use_cv = TRUE)))

test_that("clinical columns reach the models as predictors", {
  expect_setequal(forced, c("Age", "Sex_Male", "Total_IgE_kUL", "Atopic_dermatitis_Yes"))
  expect_true(all(forced %in% prep$candidates))                           # never screened out
  expect_equal(length(setdiff(prep$candidates, forced)), 15)
  expect_false(anyNA(prep$test[, forced]))                                 # imputed from the training rows
})

test_that("every model trains, is scored on the held-out samples and ranks features", {
  for (nm in names(fits)) {
    r <- fits[[nm]]
    expect_false(isTRUE(r$skipped), label = nm)
    expect_equal(r$validation$n_test, nrow(split$test), label = nm)
    expect_gt(r$metrics$auc, 0.8, label = nm)
    expect_true(r$metrics$auc_low <= r$metrics$auc && r$metrics$auc <= r$metrics$auc_high, label = nm)
    expect_gt(length(ranked(r)), 0, label = nm)
  }
})

consensus <- consensus_table(lapply(fits, function(r) utils::head(ranked(r), 20)))

test_that("the consensus finds biomarkers, peptides and clinical alike", {
  expect_gt(nrow(consensus), 3)
  expect_true(all(consensus$models >= 2))
  expect_true(any(grepl("^Ig", consensus$peptide)))                        # peptide biomarkers
  expect_true("Total_IgE_kUL" %in% consensus$peptide)                      # the clinical marker that separates the groups
})

test_that("the report and the workbook build from these results", {
  r <- list(meta = list(date = "test", session = "test", app_version = "test", r_version = R.version.string,
                        packages = data.frame(Package = "caret", Version = "x")),
            input = list(arrays = 120, features = 514, groups = table(clinical$Group)),
            stats = list(target = "Group", results = stats, top = utils::head(stats[order(stats$p.adj), ], 20)),
            ml = list(label = fits[[1]]$validation_label, consensus = consensus,
                      validation = do.call(rbind, lapply(names(fits), function(nm) with(fits[[nm]]$metrics,
                        data.frame(Model = nm, AUC = auc, AUC_low = auc_low, AUC_high = auc_high, Accuracy = accuracy))))))
  pdf_file <- withr::local_tempfile(fileext = ".pdf"); xlsx <- withr::local_tempfile(fileext = ".xlsx")
  build_pdf_report(pdf_file, r)
  build_results_workbook(xlsx, r)
  expect_identical(readBin(pdf_file, "raw", 4), charToRaw("%PDF"))
  expect_true("ML_consensus" %in% openxlsx::getSheetNames(xlsx))
})
