variable "subscription_id" {
  type = string
}

variable "resource_group" {
  type    = string
  default = "rg-siot"
}

variable "vnet_name" {
  type    = string
  default = "vnet-siot"
}

variable "acr_name" {
  description = "Globally unique registry name (letters and digits only)"
  type        = string
  default     = "acrsecureiotupf"
}

# The student subscription allows 6 vCPUs per region; the Wazuh VM uses 2.
variable "node_size" {
  type    = string
  default = "Standard_B2s_v2"
}

variable "node_count" {
  type    = number
  default = 2
}
