---
page_title: "Installing the PowerShell module"
description: |-
  The exchangeonlinemanagement provider requires the ExchangeOnlineManagement
  PowerShell module to already be installed. How to install it, including with
  Terraform itself.
---

# Installing the PowerShell module

This provider runs the `ExchangeOnlineManagement` module's cmdlets. It does not
ship them. **The module must already be installed on the machine that runs
`terraform`**, and the provider will refuse to configure itself if it is not:

```
The exchangeonlinemanagement provider requires the ExchangeOnlineManagement
PowerShell module (major version 3, 3.0.0 or later) to be installed on the
machine running terraform, and it could not be loaded: ...
```

The fix is one line. With PowerShellGet (`Install-Module`, the classic
installer):

```powershell
Install-Module ExchangeOnlineManagement -Scope CurrentUser -MinimumVersion 3.0.0 -MaximumVersion 3.999.999
```

Or with PSResourceGet (`Install-PSResource`, which ships with PowerShell 7.4
and later):

```powershell
Install-PSResource ExchangeOnlineManagement -Scope CurrentUser -Version '[3.0.0,4.0.0)'
```

Whether the module is installed is a property of the machine, not of your
infrastructure, so most teams handle it where they handle their other
prerequisites: the CI image, a container layer, a configuration-management run,
or a developer setup script. The rest of this page is for when you would rather
express it in Terraform.

## Supported versions

The provider supports **one major version of the module at a time: currently
3.x** (3.0.0 or later, below 4.0).

Major versions are where Microsoft removes or reshapes cmdlets and parameters,
and those cmdlets are what this provider's resources are built from. Running
against a major version nobody has checked could fail partway through an
apply, or quietly do something different from what the plan said. So the
provider will not do it:

- It imports **the newest 3.x installed** and ignores anything else. If you
  also have a newer major for other work, the two coexist; no need to
  uninstall it.
- If no 3.x is installed, the provider fails at configuration time and lists
  the versions it did find.
- Within 3.x, newer is better. Keep the module updated as usual; Microsoft
  retires old versions on the service side.

When Microsoft ships a new major, a provider release will check the resources
against it and raise the supported major. The release notes will say so. Until
then, keep a 3.x installed.

Pin your own install scripts to the supported major as well. An
unpinned `Install-Module ExchangeOnlineManagement` installs the newest version,
which after a new major ships will not be one the provider accepts.

## Where the module has to be

The provider hosts PowerShell **in-process** — it does not launch `pwsh` — so
it inherits whatever `PSModulePath` the `terraform` process has. Two
consequences:

- `Install-Module -Scope CurrentUser` installs to the per-user module directory
  (`~/Documents/PowerShell/Modules` on Windows,
  `~/.local/share/powershell/Modules` on Linux and macOS), which is on the
  default `PSModulePath`. That normally just works.
- If the module lives anywhere else — a vendored directory, a shared network
  path, an `-Scope AllUsers` install under a different account — tell the
  provider where with `module_path`:

  ```terraform
  provider "exchangeonlinemanagement" {
    module_path = "/opt/powershell-modules"
    # ...
  }
  ```

## Installing it with Terraform

The natural fit is the generic
[`markdomansky/powershell`](https://registry.terraform.io/providers/markdomansky/powershell)
provider, which runs PowerShell scripts as a Terraform resource. Unlike a
`terraform_data` + `local-exec` provisioner, its `read_script` runs on every
refresh, so the resource genuinely tracks whether the module is still installed
instead of just remembering that it once ran.

> ### This must be a separate root module and a separate apply
>
> A provider is configured *before* any resource in the same configuration is
> applied, and there is no `depends_on` for a provider block. So an install
> resource sitting next to your mailboxes cannot be ordered ahead of the
> `exchangeonlinemanagement` provider's startup — the provider would try to
> load the module and fail while the install resource is still waiting its
> turn.
>
> Put the bootstrap in its own root module and apply it first. This is a
> one-time, per-machine operation, so a separate state is the honest model
> anyway.

### `bootstrap/main.tf`

```terraform
terraform {
  required_providers {
    powershell = {
      source  = "markdomansky/powershell"
      version = "~> 0.1"
    }
  }
}

variable "major_version" {
  type        = number
  default     = 3
  description = "The ExchangeOnlineManagement major version the exchangeonlinemanagement provider supports."
}

resource "powershell_script" "exchange_online_management" {
  # Install-Module is chatty and the engine fails any operation that writes to
  # the error stream, so everything is silenced deliberately and the whole
  # thing is guarded to stay idempotent.
  create_script = <<-PS
    $ErrorActionPreference = 'Stop'
    $ProgressPreference    = 'SilentlyContinue'

    # Only the supported major counts: a newer major installed for other work
    # neither satisfies the provider nor needs removing.
    $major = [int]$InputData.major_version
    $installed = Get-Module -ListAvailable -Name ExchangeOnlineManagement |
        Where-Object { $_.Version.Major -eq $major } |
        Sort-Object Version -Descending | Select-Object -First 1

    if (-not $installed) {
        Install-Module -Name ExchangeOnlineManagement `
            -MinimumVersion "$major.0.0" -MaximumVersion "$major.999.999" `
            -Scope CurrentUser -Force -AllowClobber -Confirm:$false | Out-Null

        $installed = Get-Module -ListAvailable -Name ExchangeOnlineManagement |
            Where-Object { $_.Version.Major -eq $major } |
            Sort-Object Version -Descending | Select-Object -First 1
    }

    @{
        id      = 'ExchangeOnlineManagement'
        version = [string]$installed.Version
        path    = [string]$installed.ModuleBase
    }
  PS

  # Emitting nothing tells Terraform the module is gone, so a machine that lost
  # it plans a reinstall.
  read_script = <<-PS
    $ErrorActionPreference = 'Stop'

    $major = [int]$InputData.major_version
    $installed = Get-Module -ListAvailable -Name ExchangeOnlineManagement |
        Where-Object { $_.Version.Major -eq $major } |
        Sort-Object Version -Descending | Select-Object -First 1
    if (-not $installed) { return }

    @{
        id      = 'ExchangeOnlineManagement'
        version = [string]$installed.Version
        path    = [string]$installed.ModuleBase
    }
  PS

  # Destroy leaves the module in place: it is a machine-level prerequisite that
  # other things may depend on. Replace this with Uninstall-Module if you would
  # rather `terraform destroy` clean up.
  delete_script = "# Intentionally left installed."

  input_data = jsonencode({
    major_version = var.major_version
  })
}

output "module_version" {
  value = jsondecode(powershell_script.exchange_online_management.output_data).version
}

output "module_path" {
  description = "Feed this to the exchangeonlinemanagement provider's module_path if it is not on the default PSModulePath."
  value       = jsondecode(powershell_script.exchange_online_management.output_data).path
}
```

Apply it once per machine, then apply your real configuration:

```console
$ terraform -chdir=bootstrap init && terraform -chdir=bootstrap apply
$ terraform init && terraform apply
```

### The lighter alternative

If you do not want a second provider, `terraform_data` with a `local-exec`
provisioner does the install with nothing extra to download:

```terraform
resource "terraform_data" "exchange_online_management" {
  provisioner "local-exec" {
    interpreter = ["pwsh", "-NoProfile", "-Command"]
    command     = <<-PS
      if (-not (Get-Module -ListAvailable -Name ExchangeOnlineManagement |
                Where-Object { $_.Version.Major -eq 3 })) {
          Install-Module ExchangeOnlineManagement `
              -MinimumVersion 3.0.0 -MaximumVersion 3.999.999 `
              -Scope CurrentUser -Force -Confirm:$false
      }
    PS
  }
}
```

The trade-off: a provisioner runs once at create time and is never re-checked,
so if the module is later removed Terraform will not notice. The same
"separate root module, separate apply" rule applies.

## Verifying your setup

Check the setup with Terraform itself, not with `pwsh`. The provider runs its
own PowerShell rather than launching `pwsh`, and `pwsh` adds its own module
folders, so `Get-Module -ListAvailable` at a `pwsh` prompt can list modules the
provider will not find. The only reliable check is a run through the provider.

The repository's
[`examples/verify`](https://github.com/markdomansky/terraform-provider-exchangeonlinemanagement/tree/main/examples/verify)
configuration does that and changes nothing in Exchange Online: it looks up one
existing mailbox. Once you have also [registered the Entra
application](app-registration), set the connection details in the
environment and plan it:

```console
$ export EXO_ORGANIZATION=contoso.onmicrosoft.com
$ export EXO_APP_ID=36ee4c6c-0812-40a2-b820-b22ebd02bce3
$ export EXO_CERTIFICATE_PATH=/etc/terraform/exo.pfx
$ export EXO_CERTIFICATE_PASSWORD='...'
$ terraform init
$ terraform plan -var mailbox=someone@contoso.com
```

If the plan shows a `verified` output with that mailbox's display name, the
module loaded, its version is supported, the certificate authenticated, and the
app can read mailboxes. Run it from the same kind of shell, as the same user,
that will run your real configuration. A CI job and an interactive session can
see different modules.

To see which copy of the module the provider loaded, set `TF_LOG=INFO` and look
for the `PowerShell environment` lines. The provider logs one before startup
and one after, and the second lists every module it imported, with versions and
paths, even when startup fails. Both also give the provider's own PowerShell and
.NET versions. The fields come in no fixed order. Abridged:

```text
[INFO]  provider.terraform-provider-exchangeonlinemanagement: PowerShell environment: modules=["ExchangeOnlineManagement 3.11.1 (/home/you/.local/share/powershell/Modules/ExchangeOnlineManagement/3.11.1)", "PackageManagement 1.4.8.1 (...)", "PowerShellGet 2.2.6 (...)"] phase=startup pshost_powershell_version=7.7.0 ...
```

### When it fails

The provider stops at configuration time with one of these messages:

| The message says | Cause | Fix |
|---|---|---|
| *requires the ExchangeOnlineManagement PowerShell module … could not be loaded* | No supported version is installed where the provider looks. | Install it (see the top of this page), or point `module_path` at the folder that contains it. |
| *supports ExchangeOnlineManagement major version 3 only … the versions installed are: …* | Only other major versions are installed. | Install a 3.x alongside them. See [Supported versions](#supported-versions). |
| *… is installed but could not be loaded: The required module 'PackageManagement' is not loaded* | The module was installed without its dependencies (with `-SkipDependencyCheck`, say, or copied into place), so the only copies of `PackageManagement` and `PowerShellGet` are the ones inside `pwsh`'s own folder, and the provider does not search that folder. | Run `Install-Module PackageManagement, PowerShellGet -Scope CurrentUser`, or set `module_path` to `pwsh`'s `Modules` folder (`/opt/microsoft/powershell/7/Modules` on Linux). Running `terraform` from a `pwsh` prompt also works, because `pwsh` passes its module path on. |
| *… is installed but could not be loaded: …* (anything else) | The module itself fails to load. The rest of the message is PowerShell's own error. | Reinstall the module. If the error persists, it is a module problem: try another 3.x version. |
| *No Exchange Online certificate configured* | The connection settings are not visible to this process. | Check the `EXO_*` variables are exported in the shell that runs `terraform`, or set the attributes in the provider block. |
| *certificate_path '…' does not exist* | The PFX path is wrong on this machine. | Paths are resolved on the machine running `terraform`. |
| An `AADSTS…` error from `Connect-ExchangeOnline` | The certificate, app ID or tenant does not match the app registration. | See [Registering the Entra application](app-registration). |
| An access or role error while reading the mailbox | The app lacks `Exchange.ManageAsApp` admin consent or an Exchange role. | See [Registering the Entra application](app-registration). |
| *no mailbox matched* (from `examples/verify` only) | Connected and authorized, but the lookup found nothing. | Check the address. If it is right, the app's role may be scoped so that it does not cover that mailbox. |
