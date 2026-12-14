# comments.R
# A simple comment board: read/write comments to a CSV file with a file lock.

# Column names of the comments table
.comments_columns <- function() {
  c("id", "user_id", "user_id_optional", "sample_id", "content",
    "created_at", "reply_to", "is_resolved", "deleted")
}

# Read comments from a CSV file. Returns an empty data.frame with the correct
# columns when the file does not exist yet.
load_comments <- function(comments_file) {
  cols <- .comments_columns()
  if (!file.exists(comments_file)) {
    return(data.frame(
      id = integer(),
      user_id = character(),
      user_id_optional = character(),
      sample_id = character(),
      content = character(),
      created_at = character(),
      reply_to = character(),
      is_resolved = logical(),
      deleted = logical(),
      stringsAsFactors = FALSE
    ))
  }
  df <- utils::read.csv(comments_file, stringsAsFactors = FALSE, fileEncoding = "UTF-8")
  # read.csv may drop all-empty columns; restore the full schema
  for (col in setdiff(cols, names(df))) {
    df[[col]] <- NA
  }
  df <- df[cols]
  df$id <- suppressWarnings(as.integer(df$id))
  df$is_resolved <- as.logical(df$is_resolved)
  df$deleted <- as.logical(df$deleted)
  df
}

# Prevent CSV/Excel formula injection: when a cell value begins with a
# character that spreadsheet apps interpret as a formula (=, +, -, @, tab, CR),
# prefix a single quote so it is opened as plain text.
.sanitize_csv_cell <- function(x) {
  x <- as.character(x)
  danger <- grepl("^[=+@-]", x)
  x[danger] <- paste0("'", x[danger])
  x
}

# Write comments atomically (temp file + rename) so concurrent readers never
# observe a partially-written file.
.save_comments <- function(comments_file, df) {
  tmp <- paste0(comments_file, ".tmp")
  char_cols <- vapply(df, is.character, logical(1))
  if (any(char_cols)) {
    df[char_cols] <- lapply(df[char_cols], .sanitize_csv_cell)
  }
  utils::write.csv(df, tmp, row.names = FALSE, fileEncoding = "UTF-8")
  if (!file.rename(tmp, comments_file)) {
    file.copy(tmp, comments_file, overwrite = TRUE)
    file.remove(tmp)
  }
  invisible(comments_file)
}

# Append a new comment under a file lock.
add_comment <- function(comments_file, user_id, user_id_optional, sample_id,
                        content, reply_to = "") {
  lck <- filelock::lock(paste0(comments_file, ".lock"), timeout = 10000)
  on.exit(filelock::unlock(lck), add = TRUE)
  df <- load_comments(comments_file)
  new_id <- if (nrow(df) == 0) 1L else max(df$id, na.rm = TRUE) + 1L
  new_row <- data.frame(
    id = new_id,
    user_id = as.character(user_id),
    user_id_optional = as.character(user_id_optional),
    sample_id = as.character(sample_id),
    content = as.character(content),
    created_at = format(Sys.time(), "%Y-%m-%d %H:%M:%S"),
    reply_to = as.character(reply_to),
    is_resolved = FALSE,
    deleted = FALSE,
    stringsAsFactors = FALSE
  )
  df <- rbind(df, new_row)
  .save_comments(comments_file, df)
  invisible(new_id)
}

# Update the `is_resolved` / `deleted` flags of a comment under a file lock.
update_comment <- function(comments_file, id, is_resolved = NULL, deleted = NULL) {
  lck <- filelock::lock(paste0(comments_file, ".lock"), timeout = 10000)
  on.exit(filelock::unlock(lck), add = TRUE)
  df <- load_comments(comments_file)
  idx <- which(df$id == id)
  if (length(idx) == 0) {
    return(invisible(FALSE))
  }
  if (!is.null(is_resolved)) {
    df$is_resolved[idx] <- isTRUE(is_resolved)
  }
  if (!is.null(deleted)) {
    df$deleted[idx] <- isTRUE(deleted)
  }
  .save_comments(comments_file, df)
  invisible(TRUE)
}

# ---------------------------------------------------------------------------
# Keeping the comment board in sync with the current data source
# ---------------------------------------------------------------------------

# Normalise a sample identifier as stored in the comments table.
# `.sanitize_csv_cell()` prefixes a single quote when a value could be read as
# a spreadsheet formula, so one level of that prefix is removed before the
# identifier is compared with the sample metadata.
.normalize_sample_id <- function(x) {
  x <- as.character(x)
  x[is.na(x)] <- ""
  sub("^'", "", x)
}

# Read the sample metadata that currently exists on disk.
#
# The data curators add or remove datasets by editing the parameter file and
# the files it points to, without restarting the app. The comment board must
# therefore not rely on the metadata snapshot taken when the server started:
# the parameter file is re-read and every row is re-validated, so added
# datasets become selectable and removed datasets disappear from the sample
# list. Rows whose data file is gone are dropped; a report directory that
# disappeared only clears `Reports.second` (instead of dropping a still valid
# sample, and instead of letting `check_metadata()` abort the refresh).
#
# @param parameterfile path of the metadata (.rds) file of the data source.
# @param supported_file_types file extensions used to derive missing sample
#   names, as in `check_metadata()`.
# @return a validated metadata data.frame (possibly with zero rows), or `NULL`
#   when the parameter file itself cannot be read. Callers keep the previous
#   sample list in that case, so a transient read error never empties the
#   comment board.
.read_live_sample_meta <- function(parameterfile,
                                   supported_file_types = c("rds", "qs2")) {
  if (is.null(parameterfile) || length(parameterfile) != 1L ||
      is.na(parameterfile) || !nzchar(parameterfile) ||
      !file.exists(parameterfile)) {
    return(NULL)
  }
  meta <- tryCatch(readRDS(parameterfile), error = function(e) NULL)
  if (is.null(meta) || !is.data.frame(meta) ||
      !all(c("Reports.main", "Rds.path") %in% names(meta))) {
    return(NULL)
  }
  # columns that old metadata files may not contain
  if (!"Sample.name" %in% names(meta)) meta$Sample.name <- NA_character_
  if (!"Reports.second" %in% names(meta)) meta$Reports.second <- NA_character_

  # drop the datasets whose data file was deleted
  full_path <- paste(as.character(meta$Reports.main), as.character(meta$Rds.path),
                     sep = "/")
  keep <- !is.na(full_path) & nzchar(full_path) & file.exists(full_path)
  meta <- meta[keep, , drop = FALSE]

  if (nrow(meta) == 0) {
    return(meta[c("Reports.main", "Rds.path", "Reports.second", "Sample.name")])
  }

  second <- meta$Reports.second
  gone <- !is.na(second) & !dir.exists(as.character(second))
  if (any(gone)) {
    second <- as.character(second)
    second[gone] <- NA_character_
    meta$Reports.second <- second
  }

  # reuse the validation / naming / ordering rules of the data page
  meta <- tryCatch(
    check_metadata(parameters = meta, supported_file_types = supported_file_types),
    error = function(e) NULL
  )
  meta
}

# Canonical identifier of every dataset row in the comment board.
#
# `Rds.path` is NOT unique: several datasets are often stored in one file (every
# "merged-organ-level-*" subset of a merged .qs2, for instance). Using it as the
# value of a `selectInput` made the browser (selectize keys its options by value)
# collapse those datasets into a single entry, so the sample filter listed fewer
# datasets than the data page, newly added datasets never showed up, and a
# dataset whose file was shared with a sibling could not be removed from the
# list. The data page already identifies a dataset by its full path, so the
# comment board uses the same key; anything that is still duplicated is
# disambiguated so that one select option exists per dataset.
.sample_ids <- function(full_path, rds_path = NULL, sample_name = NULL) {
  ids <- .normalize_sample_id(full_path)
  if (anyDuplicated(ids)) {
    alt <- .normalize_sample_id(if (is.null(sample_name)) rds_path else sample_name)
    dup <- ids %in% ids[duplicated(ids)]
    ids[dup] <- paste0(ids[dup], "::", alt[dup])
  }
  if (anyDuplicated(ids)) {
    ids <- paste0(ids, "::", stats::ave(seq_along(ids), ids, FUN = seq_along))
  }
  ids
}

# How many datasets carry `key` (first match wins, count is reported)
.lookup_key <- function(x, key, ids) {
  key <- .normalize_sample_id(key)
  usable <- nzchar(key)
  tab <- table(key[usable])
  hit <- match(x, names(tab))
  list(
    id = ifelse(is.na(hit), NA_character_, ids[match(x, key)]),
    n  = ifelse(is.na(hit), 0L, as.integer(tab[hit]))
  )
}

# Resolve the `sample_id` values stored in comments.csv to the current datasets.
#
# Rows written by older versions store `Rds.path`, which may be shared by several
# datasets. Priority: exact canonical id -> `Rds.path` that belongs to exactly one
# dataset -> sample name that belongs to exactly one dataset. Anything else is
# unresolved (`id = NA`) and `n` says how many datasets matched the raw value, so
# callers can keep ambiguous legacy rows visible instead of hiding them.
.resolve_sample_ids <- function(sample_id, ids, rds_paths = character(),
                                labels = character()) {
  x <- .normalize_sample_id(sample_id)
  id <- rep(NA_character_, length(x))
  n <- integer(length(x))

  hit <- match(x, ids)
  id[!is.na(hit)] <- ids[hit[!is.na(hit)]]
  n[!is.na(hit)] <- 1L

  for (key in list(rds_paths, labels)) {
    need <- is.na(id) & nzchar(x)
    if (!any(need)) next
    found <- .lookup_key(x[need], key, ids)
    id[need] <- found$id
    n[need] <- found$n
  }
  list(id = id, n = n)
}
