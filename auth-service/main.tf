data "aws_secretsmanager_secret_version" "auth_db" {
  secret_id = var.auth_db_secret_arn
}

data "aws_secretsmanager_secret_version" "auth_jwt" {
  secret_id = "saas/${var.environment}/auth-jwt"
}

locals {
  auth_jwt = jsondecode(data.aws_secretsmanager_secret_version.auth_jwt.secret_string)
}

resource "aws_secretsmanager_secret" "auth_service" {
  name                    = "saas/auth-service"
  recovery_window_in_days = 7
}

resource "aws_secretsmanager_secret_version" "auth_service" {
  secret_id = aws_secretsmanager_secret.auth_service.id
  secret_string = jsonencode({
    # RDS enforces TLS (rds.force_ssl=1, the PG16 default): a non-SSL connection is
    # rejected with "no pg_hba.conf entry ... no encryption". sslmode=require encrypts
    # without CA verification (RDS presents an Amazon-signed cert).
    # The password is percent-encoded (# -> %23, & -> %26 — the only URL-unsafe chars
    # modules/rds override_special can produce) so a generated password can't corrupt
    # the URL (an unencoded '#' is read as a fragment -> "invalid port number").
    DATABASE_URL       = "postgresql://${local.db.username}:${replace(replace(local.db.password, "#", "%23"), "&", "%26")}@${local.db.endpoint}/${local.db.db_name}?sslmode=require"
    JWT_SECRET         = local.auth_jwt.secret
    JWT_REFRESH_SECRET = local.auth_jwt.refresh_secret
    ACCESS_TOKEN_TTL   = "15m"
    REFRESH_TOKEN_TTL  = "7d"
  })
}
