# =====================================================================
# Remote state in Azure Storage
# =====================================================================
# Terraform cannot create the storage that holds its own state, so the
# CD pipeline creates it first (scripts/cd/bootstrap-tfstate.sh - safe
# to run every time). Same names there and here.
# =====================================================================
terraform {
  backend "azurerm" {
    resource_group_name  = "rg-apexpay-tfstate"
    storage_account_name = "apexpaytfstaterk08"
    container_name       = "tfstate"
    key                  = "apexpay.tfstate"
  }
}
