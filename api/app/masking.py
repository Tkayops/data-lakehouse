"""Applies the policy's mask_tags. Columns are tagged in governance.dataset_column.pii_tag."""

# Tags whose columns are removed outright. birth_date is generalised to the year; patient_id becomes the research ID.
REMOVED = {"name", "national_id", "phone", "email", "address", "free_text"}


def select_expressions(columns: dict[str, dict], wanted: list[str], mask_tags: set[str], quote) -> tuple[list[str], list[str]]:
    """SQL select list for a dataset, plus the names of columns removed by masking."""
    exprs, removed = [], []
    for name in wanted:
        tag = columns[name]["pii_tag"]
        q = quote(name)
        if tag in mask_tags and tag in REMOVED:
            removed.append(name)
        elif tag == "national_id" and columns[name]["type"] == "bytea":
            exprs.append(f"governance.reveal(t.{q}) AS {q}")  # stored encrypted (migration 022)
        elif tag == "birth_date" and "birth_date" in mask_tags:
            exprs.append(f"extract(year from t.{q})::int AS {q}")
        elif tag == "patient_id" and "patient_id" in mask_tags:
            exprs.append(f"(SELECT p.research_id FROM core.patient p WHERE p.patient_id = t.{q}) AS {q}")
        else:
            exprs.append(f"t.{q}")
    return exprs, removed


def filter_allowed(columns: dict[str, dict], name: str, mask_tags: set[str]) -> bool:
    """Masked columns cannot be filtered on; otherwise a caller could probe for hidden values."""
    return columns[name]["pii_tag"] not in mask_tags
