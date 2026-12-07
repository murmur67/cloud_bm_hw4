terraform {
  required_version = ">= 1.5"
  required_providers {
    yandex = {
      source  = "yandex-cloud/yandex"
      version = ">= 0.130, < 1.0"
    }
  }
}

variable "folder_id" {
  type = string
}

variable "ssh_public_key_path" {
  type    = string
  default = "~/.ssh/hw4.pub"
}

variable "test_vm_ip" {
  type    = string
  default = "10.42.0.17"
}

provider "yandex" {
  folder_id = var.folder_id
}

data "yandex_vpc_subnet" "existing" {
  name      = "hw4-subnet"
  folder_id = var.folder_id
}

data "yandex_compute_image" "ubuntu" {
  family = "ubuntu-2204-lts"
}

resource "yandex_vpc_security_group" "alb" {
  name       = "hw4-alb-sg"
  network_id = data.yandex_vpc_subnet.existing.network_id

  ingress {
    protocol       = "TCP"
    port           = 80
    v4_cidr_blocks = ["0.0.0.0/0"]
  }
  ingress {
    protocol          = "TCP"
    port              = 30080
    predefined_target = "loadbalancer_healthchecks"
  }
  egress {
    protocol       = "TCP"
    port           = 8080
    v4_cidr_blocks = data.yandex_vpc_subnet.existing.v4_cidr_blocks
  }
}

resource "yandex_vpc_security_group" "web" {
  name       = "hw4-web-sg"
  network_id = data.yandex_vpc_subnet.existing.network_id

  ingress {
    protocol          = "TCP"
    port              = 8080
    security_group_id = yandex_vpc_security_group.alb.id
  }
  ingress {
    protocol       = "TCP"
    port           = 22
    v4_cidr_blocks = ["${var.test_vm_ip}/32"]
  }
}

resource "yandex_compute_instance" "web" {
  for_each    = toset(["hw4-web-1", "hw4-web-2"])
  name        = each.key
  hostname    = each.key
  zone        = data.yandex_vpc_subnet.existing.zone
  platform_id = "standard-v3"

  resources {
    cores         = 2
    core_fraction = 20
    memory        = 2
  }

  boot_disk {
    auto_delete = true
    initialize_params {
      image_id = data.yandex_compute_image.ubuntu.id
      type     = each.key == "hw4-web-1" ? "network-ssd" : "network-hdd"
      size     = 10
    }
  }

  network_interface {
    subnet_id          = data.yandex_vpc_subnet.existing.id
    nat                = false
    security_group_ids = [yandex_vpc_security_group.web.id]
  }

  metadata = {
    user-data = replace(file("${path.module}/cloud-init.yaml"), "REPLACE_WITH_PUBLIC_SSH_KEY", trimspace(file(pathexpand(var.ssh_public_key_path))))
  }
}

resource "yandex_alb_target_group" "web" {
  name = "hw4-web-targets"

  dynamic "target" {
    for_each = yandex_compute_instance.web
    content {
      subnet_id  = data.yandex_vpc_subnet.existing.id
      ip_address = target.value.network_interface[0].ip_address
    }
  }
}

resource "yandex_alb_backend_group" "web" {
  name = "hw4-web-backends"

  http_backend {
    name             = "web"
    port             = 8080
    target_group_ids = [yandex_alb_target_group.web.id]

    load_balancing_config {
      mode            = "ROUND_ROBIN"
      panic_threshold = 0
    }

    healthcheck {
      interval            = "3s"
      timeout             = "1s"
      healthy_threshold   = 2
      unhealthy_threshold = 2
      healthcheck_port    = 8080
      http_healthcheck {
        path = "/health"
      }
    }
  }
}

resource "yandex_alb_http_router" "web" {
  name = "hw4-web-router"
}

resource "yandex_alb_virtual_host" "web" {
  name           = "hw4-web-host"
  http_router_id = yandex_alb_http_router.web.id

  route {
    name = "web"
    http_route {
      http_route_action {
        backend_group_id = yandex_alb_backend_group.web.id
      }
    }
  }
}

resource "yandex_alb_load_balancer" "web" {
  name               = "hw4-alb"
  network_id         = data.yandex_vpc_subnet.existing.network_id
  security_group_ids = [yandex_vpc_security_group.alb.id]

  allocation_policy {
    location {
      zone_id   = data.yandex_vpc_subnet.existing.zone
      subnet_id = data.yandex_vpc_subnet.existing.id
    }
  }

  listener {
    name = "http"
    endpoint {
      address {
        external_ipv4_address {}
      }
      ports = [80]
    }
    http {
      handler {
        http_router_id = yandex_alb_http_router.web.id
      }
    }
  }
}

output "alb_ip" {
  value = yandex_alb_load_balancer.web.listener[0].endpoint[0].address[0].external_ipv4_address[0].address
}

output "backend_ips" {
  value = { for name, vm in yandex_compute_instance.web : name => vm.network_interface[0].ip_address }
}
