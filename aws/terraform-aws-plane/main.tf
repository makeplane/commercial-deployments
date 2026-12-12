data "aws_region" "current" {}
data "aws_caller_identity" "current" {}

data "aws_availability_zones" "available" {
  # checkov:skip=CKV_AWS_394:The module takes the first az_count zones by name; zones AWS adds later sort after them, so the set doesn't shift.
  state = "available"

  filter {
    name   = "opt-in-status"
    values = ["opt-in-not-required"]
  }
}

locals {
  azs = slice(data.aws_availability_zones.available.names, 0, var.az_count)

  # Path A: the module installs Traefik, Plane's routes and the certificates. Path B: none of them.
  automated    = var.ingress.mode == "automated"
  lets_encrypt = local.automated && var.acme_email != null

  # Plane's email intake domain: a subdomain, so its MX record never collides with a CNAME on domain.
  # No load balancer without the email service.
  email = merge(var.email, {
    smtp_domain   = var.domain == null ? var.email.smtp_domain : coalesce(var.email.smtp_domain, "intake.${var.domain}")
    load_balancer = var.email.enabled && var.email.load_balancer
  })
  region     = data.aws_region.current.region
  account_id = data.aws_caller_identity.current.account_id
  # Customer secrets: External Secrets reads this region's Secrets Manager and is granted each exact ARN, so
  # only a full ARN (with its 6-character suffix) in this account and region works.
  secret_arn_regex  = "^arn:aws[a-z-]*:secretsmanager:${local.region}:${local.account_id}:secret:[A-Za-z0-9/_+=.@-]+-[A-Za-z0-9]{6}$"
  secret_arn_format = "a full Secrets Manager secret ARN in this account and region, as aws secretsmanager create-secret prints it (arn:aws:secretsmanager:${local.region}:${local.account_id}:secret:<name>-<6 characters>)"

  # Dotted-quad IPv4 with a prefix; cidrhost() checks the ranges (it also accepts IPv6).
  ipv4_cidr_regex = "^[0-9]{1,3}(\\.[0-9]{1,3}){3}/[0-9]{1,2}$"

  # Plane AI's embedding models (pi/core/embedding_config.py) and their vector dimensions; Bedrock
  # ones with the Bedrock model ID behind pi's key.
  pi_embedding_dimensions = {
    "bedrock/amazon.titan-embed-text-v1"   = 1536
    "bedrock/amazon.titan-embed-text-v2"   = 1024
    "bedrock/cohere.embed-english-v3"      = 1024
    "bedrock/cohere.embed-multilingual-v3" = 1024
    "cohere/embed-v4.0"                    = 1536
    "cohere/embed-english-v3.0"            = 1024
    "cohere/embed-english-v2.0"            = 4096
  }
  pi_bedrock_embedding_models = {
    "bedrock/amazon.titan-embed-text-v1"   = "amazon.titan-embed-text-v1"
    "bedrock/amazon.titan-embed-text-v2"   = "amazon.titan-embed-text-v2:0"
    "bedrock/cohere.embed-english-v3"      = "cohere.embed-english-v3"
    "bedrock/cohere.embed-multilingual-v3" = "cohere.embed-multilingual-v3"
  }
  # Plane AI needs the release whose pi keeps Cohere's Authorization header when OpenSearch reads the key from Secrets
  # Manager (key mode); Bedrock, tested only on builds with that fix, is held to it too. Placeholder until it's known.
  pi_min_plane_version = "v99.0.0"

  pi_mode = var.enable_components.pi ? var.pi.provider : null
  pi_embedding_model = {
    bedrock  = var.pi.bedrock.embedding_model
    api_keys = var.pi.api_keys.embedding_model
  }
  # The api sizes its search indexes with this too, so it follows pi.provider whether pi is on or off.
  pi_embedding_dimension = local.pi_embedding_dimensions[local.pi_embedding_model[var.pi.provider]]
  # pi.api_keys.chat_provider => the env var pi reads the chat key from.
  pi_chat_key_envs = {
    openai    = "OPENAI_API_KEY"
    anthropic = "CLAUDE_API_KEY"
    xai       = "XAI_API_KEY"
    baseten   = "BASETEN_API_KEY"
    meta      = "META_API_KEY"
    custom    = "CUSTOM_LLM_API_KEY"
  }
  pi_chat_custom = local.pi_mode == "api_keys" && var.pi.api_keys.chat_provider == "custom"
  # The env var pi reads each key from => the secret holding it, and the JSON field (null: plain text).
  pi_api_key_secrets = local.pi_mode == "api_keys" ? {
    (local.pi_chat_key_envs[var.pi.api_keys.chat_provider]) = { arn = var.pi.api_keys.chat_key_secret_arn, property = var.pi.api_keys.chat_key_json_field }
    COHERE_API_KEY                                          = { arn = var.pi.api_keys.embedding_key_secret_arn, property = var.pi.api_keys.embedding_key_json_field }
  } : {}

  tags = merge(var.tags, {
    "plane.so/deployment" = var.name
    "managed-by"          = "terraform-aws-plane"
  })
}

module "network" {
  source = "./modules/network"

  name               = var.name
  cidr               = var.vpc_cidr
  azs                = local.azs
  single_nat_gateway = var.single_nat_gateway
  tags               = local.tags
}

module "cluster" {
  source = "./modules/cluster"

  name                         = var.name
  kubernetes_version           = var.kubernetes_version
  vpc_id                       = module.network.vpc_id
  private_subnet_ids           = module.network.private_subnet_ids
  public_access_cidrs          = var.cluster_endpoint_public_access_cidrs
  cluster_admin_principal_arns = var.cluster_admin_principal_arns
  node_group                   = var.node_group
  addon_versions               = var.addon_versions
  tags                         = local.tags
}

module "data" {
  source = "./modules/data"

  name                      = var.name
  domain                    = var.domain
  vpc_id                    = module.network.vpc_id
  private_subnet_ids        = module.network.private_subnet_ids
  allowed_security_group_id = module.cluster.node_security_group_id
  postgres                  = var.postgres
  redis                     = var.redis
  rabbitmq                  = var.rabbitmq
  opensearch                = var.opensearch
  bucket_force_destroy      = var.bucket_force_destroy
  tags                      = local.tags
}

# install_plane = false stops after the network, cluster and data services; these got a count with it, so
# installs from before keep their resources.
moved {
  from = module.addons
  to   = module.addons[0]
}

moved {
  from = module.edge
  to   = module.edge[0]
}

moved {
  from = module.plane
  to   = module.plane[0]
}

module "addons" {
  source = "./modules/addons"
  count  = var.install_plane ? 1 : 0

  name                 = var.name
  region               = local.region
  cluster_name         = module.cluster.cluster_name
  vpc_id               = module.network.vpc_id
  vpc_cidr             = var.vpc_cidr
  public_subnet_ids    = module.network.public_subnet_ids
  private_subnet_ids   = module.network.private_subnet_ids
  install_traefik      = local.automated
  allowed_cidrs        = var.ingress.allowed_cidrs
  load_balancer_scheme = var.ingress.scheme
  issue_certificate    = local.lets_encrypt
  certificate_secret_arns = concat(compact([
    local.automated ? var.ingress.tls_certificate_secret_arn : null,
    local.email.enabled ? local.email.certificate_secret_arn : null,
  ]), distinct([for s in values(local.pi_api_key_secrets) : s.arn]))
  secret_arns = module.data.secret_arns
  kms_key_arn = module.data.kms_key_arn
  tags        = local.tags

  # Helm releases need the node group and the creator's access entry, not only the control
  # plane. An explicit signal instead of a module-level depends_on, which would defer every
  # data source inside the module and make plans noisy.
  cluster_ready = module.cluster.ready
}

# The NLB in front of the module's Traefik (path A). The module creates no DNS records.
module "edge" {
  source = "./modules/edge"
  count  = var.install_plane ? 1 : 0

  install_traefik    = local.automated
  load_balancer_name = module.addons[0].load_balancer_name
  addons_ready       = module.addons[0].ready
}

module "plane" {
  source = "./modules/plane"
  count  = var.install_plane ? 1 : 0

  name              = var.name
  region            = local.region
  cluster_name      = module.cluster.cluster_name
  domain            = var.domain
  plane_version     = var.plane_version
  chart_version     = var.chart_version
  vpc_cidr          = var.vpc_cidr
  enable_components = var.enable_components
  tls_secret_name   = var.tls_secret_name
  email             = local.email
  public_subnet_ids = module.network.public_subnet_ids
  chart_repository  = var.chart_repository
  chart_name        = var.chart_name
  ingress_enabled   = local.automated
  acme_email        = local.lets_encrypt ? var.acme_email : null
  acme_server       = var.acme_server
  use_storage_proxy = var.use_storage_proxy

  tls_certificate_secret_arn = var.ingress.tls_certificate_secret_arn
  pi = {
    mode                = local.pi_mode
    embedding_model     = local.pi_mode == null ? null : local.pi_embedding_model[local.pi_mode]
    embedding_dimension = local.pi_embedding_dimension
    bedrock = local.pi_mode != "bedrock" ? null : merge(var.pi.bedrock, {
      embedding_model_id = local.pi_bedrock_embedding_models[var.pi.bedrock.embedding_model]
    })
    # custom: your own model on an OpenAI-compatible API (pi's custom LLM); null with a vendor key.
    chat = !local.pi_chat_custom ? null : {
      base_url   = var.pi.api_keys.chat_base_url
      model      = var.pi.api_keys.chat_model
      name       = coalesce(var.pi.api_keys.chat_model_name, var.pi.api_keys.chat_model)
      max_tokens = coalesce(var.pi.api_keys.chat_max_tokens, 128000)
    }
    api_key_secrets = local.pi_api_key_secrets
  }
  helm_timeout = var.helm_timeout
  plane_values = var.plane_values
  data         = module.data.plane_inputs
  tags         = local.tags

  # The chart's extraObjects need the External Secrets, cert-manager and Traefik CRDs and
  # webhooks; on destroy, Plane must go before Traefik and the LB controller.
  addons_ready = module.addons[0].ready
}

# Path A without an email certificate still works (the email app self-signs, fine for receiving
# mail); ask for one without blocking the apply.
check "email_certificate" {
  assert {
    condition     = !var.install_plane || !local.automated || !local.email.enabled || !local.email.load_balancer || local.email.certificate_secret_arn != null
    error_message = "No email certificate (email.certificate_secret_arn): the email service uses a self-signed one. That's fine for receiving mail; store a certificate in Secrets Manager and set email.certificate_secret_arn for a trusted one."
  }
}
