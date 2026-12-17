terraform {
  # The fixture tests use issensitive to check stdout and stderr independently.
  required_version = ">= 1.8.0"
  required_providers {
    external = {
      source  = "hashicorp/external"
      version = ">= 1.1.0"
    }
  }
}
