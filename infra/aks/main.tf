# SecureIoT — Kubernetes layer on Azure (AKS + container registry).
# Reuses the resource group and virtual network created by ../terraform,
# so the cluster and the Wazuh VM talk over a private network.
terraform {
  required_version = ">= 1.5"
  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.0"
    }
  }
}

provider "azurerm" {
  features {}
  subscription_id = var.subscription_id
}

locals {
  tags = { project = "secureiot", managed = "terraform", layer = "kubernetes" }
}

data "azurerm_resource_group" "rg" {
  name = var.resource_group
}

data "azurerm_virtual_network" "vnet" {
  name                = var.vnet_name
  resource_group_name = data.azurerm_resource_group.rg.name
}

# Dedicated subnet for the Kubernetes nodes, next to the Wazuh VM subnet.
resource "azurerm_subnet" "aks" {
  name                 = "snet-aks"
  resource_group_name  = data.azurerm_resource_group.rg.name
  virtual_network_name = data.azurerm_virtual_network.vnet.name
  address_prefixes     = ["10.10.2.0/24"]
}

# Private registry for our own images (control center, sensor simulator).
resource "azurerm_container_registry" "acr" {
  name                = var.acr_name
  resource_group_name = data.azurerm_resource_group.rg.name
  location            = data.azurerm_resource_group.rg.location
  sku                 = "Basic"
  admin_enabled       = false
  tags                = local.tags
}

resource "azurerm_kubernetes_cluster" "aks" {
  name                = "aks-siot"
  location            = data.azurerm_resource_group.rg.location
  resource_group_name = data.azurerm_resource_group.rg.name
  dns_prefix          = "aks-siot"
  sku_tier            = "Free"
  tags                = local.tags

  default_node_pool {
    name                        = "system"
    vm_size                     = var.node_size
    node_count                  = var.node_count
    vnet_subnet_id              = azurerm_subnet.aks.id
    os_disk_size_gb             = 64
    temporary_name_for_rotation = "tmp"
  }

  identity {
    type = "SystemAssigned"
  }

  # Azure CNI overlay + Calico: pods get their own address space and
  # Kubernetes NetworkPolicies are actually enforced (zero-trust between pods).
  network_profile {
    network_plugin      = "azure"
    network_plugin_mode = "overlay"
    network_policy      = "calico"
    pod_cidr            = "192.168.0.0/16"
    service_cidr        = "172.16.0.0/16"
    dns_service_ip      = "172.16.0.10"
    load_balancer_sku   = "standard"
  }

  # Kubernetes RBAC is on by default; local accounts kept for a student subscription.
  role_based_access_control_enabled = true
}

# Let the nodes pull images from our registry (no registry password anywhere).
resource "azurerm_role_assignment" "acr_pull" {
  scope                            = azurerm_container_registry.acr.id
  role_definition_name             = "AcrPull"
  principal_id                     = azurerm_kubernetes_cluster.aks.kubelet_identity[0].object_id
  skip_service_principal_aad_check = true
}

# The cluster identity manages the node subnet (needed for LoadBalancer services).
resource "azurerm_role_assignment" "subnet" {
  scope                = azurerm_subnet.aks.id
  role_definition_name = "Network Contributor"
  principal_id         = azurerm_kubernetes_cluster.aks.identity[0].principal_id
}
