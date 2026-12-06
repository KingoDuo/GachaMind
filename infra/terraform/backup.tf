# Postgres 연속 백업 저장소. user DB 의 "원본"은 여기다 — core 인스턴스 디스크는 캐시일 뿐이다.
#
#   WAL      세그먼트가 차거나 60초(archive_timeout)마다 올라온다 → 장애 시 잃는 데이터 ≤ ~60초 (요구사항 B2)
#   베이스    기동 직후 + 24시간마다 한 벌, 7벌 보관(infra/postgres/entrypoint.sh)
#   복구      core 가 어느 AZ 에 새로 뜨든 디스크가 비어 있으면 여기서 받아 재생한다 (요구사항 C2)
#
# S3 는 리전 서비스라 한 AZ 가 죽어도 남는다(여러 AZ 에 복제). 그래서 "AZ 장애에도 데이터가 산다"의 근거가 된다.
# 버저닝: WAL-G 가 오래된 백업을 지우거나 누가 실수로 덮어써도 7일 동안은 이전 판이 남는다.

resource "aws_s3_bucket" "pg_backup" {
  bucket = "gachamind-pg-backup-${data.aws_caller_identity.current.account_id}"
  # 백업 버킷은 terraform destroy 로도 비어 있지 않으면 지워지지 않게 둔다.
  force_destroy = false
  tags          = { Name = "gachamind-pg-backup" }
}

resource "aws_s3_bucket_public_access_block" "pg_backup" {
  bucket                  = aws_s3_bucket.pg_backup.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "pg_backup" {
  bucket = aws_s3_bucket.pg_backup.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "pg_backup" {
  bucket = aws_s3_bucket.pg_backup.id

  rule {
    id     = "expire-old-versions"
    status = "Enabled"
    filter {}
    noncurrent_version_expiration {
      noncurrent_days = 7
    }
    abort_incomplete_multipart_upload {
      days_after_initiation = 1
    }
  }

  depends_on = [aws_s3_bucket_versioning.pg_backup]
}

# postgres 태스크 롤: 이 버킷만 읽고 쓴다. WAL-G 가 ECS 태스크 자격증명(AWS_CONTAINER_CREDENTIALS_RELATIVE_URI)으로 쓴다.
resource "aws_iam_role" "postgres_task" {
  name               = "gachamind-postgres-task"
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks_assume.json
}

data "aws_iam_policy_document" "postgres_task" {
  statement {
    actions   = ["s3:ListBucket", "s3:GetBucketLocation"]
    resources = [aws_s3_bucket.pg_backup.arn]
  }
  statement {
    actions   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
    resources = ["${aws_s3_bucket.pg_backup.arn}/*"]
  }
}

resource "aws_iam_role_policy" "postgres_task" {
  name   = "pg-backup"
  role   = aws_iam_role.postgres_task.id
  policy = data.aws_iam_policy_document.postgres_task.json
}
