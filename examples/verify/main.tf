// Setup check: proves this machine can run the provider end to end, changing
// nothing in Exchange Online.
//
// A clean `terraform plan` here means all of these work, as seen from the
// provider itself (which is not the same as what `pwsh` sees - see the
// "Verifying your setup" section of the Installing the PowerShell module
// guide):
//
//   1. The ExchangeOnlineManagement module is found and loads.
//   2. Its version is in the major version the provider supports.
//   3. The certificate authenticates as the Entra app.
//   4. The app has the Exchange permissions and role to read mailboxes.
//
// Usage - credentials come from the environment, so nothing secret is written
// to a file:
//
//   export EXO_ORGANIZATION=contoso.onmicrosoft.com
//   export EXO_APP_ID=36ee4c6c-0812-40a2-b820-b22ebd02bce3
//   export EXO_CERTIFICATE_PATH=/etc/terraform/exo.pfx      # or, on Windows,
//   export EXO_CERTIFICATE_PASSWORD=...                     # EXO_CERTIFICATE_THUMBPRINT
//
//   terraform init
//   terraform plan -var mailbox=someone@contoso.com
//
// To see which copy of the module the provider loaded, add TF_LOG=INFO and
// look for the "PowerShell environment" line: its modules list includes
// "ExchangeOnlineManagement <version> (<path>)".

terraform {
  required_version = ">= 1.3.0" // data source postconditions

  required_providers {
    // Keep this local name. Resource types are named by the provider
    // (exchangeonlinemanagement_mailbox) and Terraform picks the provider from
    // that prefix, so a shorter local name would match none of them.
    exchangeonlinemanagement = {
      source  = "markdomansky/exchangeonlinemanagement"
      version = "~> 0.1"
    }
  }
}

// Everything comes from the EXO_* environment variables above.
provider "exchangeonlinemanagement" {}

variable "mailbox" {
  type        = string
  description = "User principal name of any existing mailbox in the tenant, e.g. someone@contoso.com. It is only read."
}

// A read-only lookup: data sources are read during `terraform plan`.
data "exchangeonlinemanagement_mailbox" "probe" {
  user_principal_name = var.mailbox

  lifecycle {
    postcondition {
      condition     = self.found
      error_message = "Connected to Exchange Online, but no mailbox matched '${var.mailbox}'. Check the address. If it is right, the app's Exchange role may not cover this mailbox (a management scope, for example)."
    }
  }
}

output "verified" {
  value = {
    display_name           = data.exchangeonlinemanagement_mailbox.probe.display_name
    primary_smtp_address   = data.exchangeonlinemanagement_mailbox.probe.primary_smtp_address
    recipient_type_details = data.exchangeonlinemanagement_mailbox.probe.recipient_type_details
  }
}
