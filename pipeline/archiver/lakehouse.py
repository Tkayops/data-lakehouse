"""Shared Iceberg setup for the raw archive."""
import os

import pyarrow as pa
from pyiceberg.catalog.sql import SqlCatalog
from pyiceberg.exceptions import NamespaceAlreadyExistsError, NoSuchTableError
from pyiceberg.partitioning import PartitionField, PartitionSpec
from pyiceberg.schema import Schema
from pyiceberg.transforms import DayTransform
from pyiceberg.types import IntegerType, LongType, NestedField, StringType, TimestamptzType

TABLE = ("raw", "cdc_events")
SCHEMA = Schema(
    NestedField(1, "topic", StringType(), required=True),
    NestedField(2, "kafka_partition", IntegerType(), required=True),
    NestedField(3, "kafka_offset", LongType(), required=True),
    NestedField(4, "source_schema", StringType(), required=False),
    NestedField(5, "source_table", StringType(), required=False),
    NestedField(6, "op", StringType(), required=False),            # c create, u update, d delete, r snapshot read
    NestedField(7, "source_ts", TimestamptzType(), required=False),  # when the change happened in the source
    NestedField(8, "record_key", StringType(), required=False),      # JSON
    NestedField(9, "before", StringType(), required=False),          # JSON row image before the change
    NestedField(10, "after", StringType(), required=False),          # JSON row image after the change
    NestedField(11, "archived_at", TimestamptzType(), required=True),
)
SPEC = PartitionSpec(PartitionField(source_id=11, field_id=1000, transform=DayTransform(), name="archived_day"))
ARROW = pa.schema([
    pa.field("topic", pa.string(), nullable=False), pa.field("kafka_partition", pa.int32(), nullable=False),
    pa.field("kafka_offset", pa.int64(), nullable=False), pa.field("source_schema", pa.string()),
    pa.field("source_table", pa.string()), pa.field("op", pa.string()),
    pa.field("source_ts", pa.timestamp("us", tz="UTC")), pa.field("record_key", pa.string()),
    pa.field("before", pa.string()), pa.field("after", pa.string()),
    pa.field("archived_at", pa.timestamp("us", tz="UTC"), nullable=False),
])


def catalog() -> SqlCatalog:
    return SqlCatalog(
        "hdw", uri=os.environ["ICEBERG_CATALOG_URI"], warehouse="s3://hdw-lakehouse/warehouse",
        **{"s3.endpoint": os.environ["HDW_S3_ENDPOINT"], "s3.access-key-id": os.environ["AWS_ACCESS_KEY_ID"],
           "s3.secret-access-key": os.environ["AWS_SECRET_ACCESS_KEY"], "s3.region": "us-east-1"})


def table(cat: SqlCatalog):
    try:
        cat.create_namespace(TABLE[0])
    except NamespaceAlreadyExistsError:
        pass
    try:
        return cat.load_table(TABLE)
    except NoSuchTableError:
        return cat.create_table(TABLE, schema=SCHEMA, partition_spec=SPEC, properties={"format-version": "2"})
