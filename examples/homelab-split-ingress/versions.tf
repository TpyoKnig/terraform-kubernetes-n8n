# Copyright (c) 2026 TpyoKnig
# SPDX-License-Identifier: MIT

terraform {
  # Matches every other example's floor and the module's own required_version.
  # See AGENTS.md → "The floor is >= 1.13" for the test-runner leak rationale.
  # The shared floor also retains the earlier override_during requirement.
  required_version = ">= 1.13"

  required_providers {
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 3.3"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "~> 3.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.0"
    }
    kubectl = {
      source  = "gavinbunney/kubectl"
      version = "~> 1.14"
    }
    time = {
      source  = "hashicorp/time"
      version = "~> 0.14"
    }
  }
}
