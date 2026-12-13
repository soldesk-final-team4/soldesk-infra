variable "resource_group_name" {
  type    = string
  default = "soldesk-rg"
}
variable "location" {
  type    = string
  default = "korea Central"
}
variable "vnet_cidr" {
  type    = string
  default = "10.20.0.0/16"
}
variable "dr_identity_id" {
  description = "Azure DR User Assigned Managed Identity Resource ID"
  type        = string
}
