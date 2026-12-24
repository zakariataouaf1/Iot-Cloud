output "cluster_name" {
  value = azurerm_kubernetes_cluster.aks.name
}

output "acr_login_server" {
  value = azurerm_container_registry.acr.login_server
}

output "get_credentials" {
  value = "az aks get-credentials -g ${data.azurerm_resource_group.rg.name} -n ${azurerm_kubernetes_cluster.aks.name}"
}
