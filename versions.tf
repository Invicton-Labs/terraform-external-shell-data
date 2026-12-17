terraform {
  # strcontains performs literal matching without allocating a list of substrings.
  required_version = ">= 1.5.0"
  required_providers {
    external = {
      source  = "hashicorp/external"
      version = ">= 1.1.0"
    }
  }
}
