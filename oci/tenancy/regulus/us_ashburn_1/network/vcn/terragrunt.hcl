include "root" {
  path = find_in_parent_folders("root.hcl")
}

include "provider" {
  path = find_in_parent_folders("_provider.hcl")
}

locals {
  region_vars = read_terragrunt_config(find_in_parent_folders("_locals.hcl"))
}

terraform {
  source = "../../../../../../atoms/oci/network/vcn"
}

inputs = {
  compartment_id             = local.region_vars.locals.compartment_id
  vcn_cidr_block             = "10.20.0.0/16"
  public_subnet_cidr_blocks  = ["10.20.1.0/24", "10.20.2.0/24"]
  private_subnet_cidr_blocks = ["10.20.3.0/24", "10.20.4.0/24"]
  availability_domains       = ["jnRJ:US-ASHBURN-AD-1", "jnRJ:US-ASHBURN-AD-2"]
  vcn_name                   = "MainVCN"

  # SSH real (porta alta) so de dentro da VCN. Nao ha IP residencial fixo para
  # restringir por CIDR, entao a internet inteira fica de fora: o operador entra
  # por sessao do OCI Bastion (unit network/bastion), cujo endpoint privado vive
  # na VCN, e os agentes administram a partir do mercurio, que ja esta na VCN.
  # Ver scripts/oci-owner-apply.sh (acesso via Bastion) antes de reabrir isto — e o
  # rollback, se um dia o Bastion faltar, esta descrito la.
  #
  # A regra da VCN abaixo ja cobre esta porta; ela fica explicita aqui porque o
  # atom sempre cria a regra de SSH, e deixar 0.0.0.0/0 nela reabriria o SSH.
  ssh_allowed_cidr = "10.20.0.0/16"
  ssh_port         = 62222

  additional_ingress_rules = [
    # Tráfego interno da VCN, liberado por inteiro. Duas razões independentes:
    #
    # 1. O cluster de dois nodes precisa disso. O agent da danebola alcança a
    #    API na 6443 por esta regra, pelo IP privado da vm-regulus — a 6443 não
    #    é mais aberta ao mundo. E 8472/udp (VXLAN do flannel) e 10250 (kubelet) não tinham
    #    regra nenhuma: sem elas a rede pod-a-pod entre nodes não sobe, o
    #    `kubectl logs` em pod da danebola falha e o Longhorn não replica entre
    #    os nodes. O iptables das duas VMs já libera essas portas; quem barrava
    #    era só a security list.
    #
    # 2. É o caminho de administração do mercurio, que alcança regulus e
    #    danebola pelos IPs privados, sem depender de porta aberta na internet.
    #    A regra usa o CIDR da VCN e não o host: o IP privado do mercurio muda
    #    a cada recriação da VM (visto em 04/09/2026), então uma regra por host
    #    passaria a apontar para endereço de ninguém no primeiro replace.
    #
    # `protocol = "all"` e não uma lista de portas: enumerar as portas do k3s
    # aqui seria uma segunda fonte da verdade para brigar com o iptables de cada
    # host, que é onde a diferenciação por VM realmente acontece.
    { source = "10.20.0.0/16", protocol = "all", description = "Trafego interno da VCN (k3s entre nodes + administracao pelo mercurio)" },
    # NENHUMA regra de 0.0.0.0/0 aqui. Esta lista vale para a subnet inteira —
    # vm-regulus, danebola e mercurio —, entao uma porta aberta aqui abre nas
    # tres: foi assim que a danebola virou um segundo origin HTTP sem proxy
    # (Traefik DaemonSet com hostPort 80/443 nela tambem). Porta publica mora
    # no NSG da VM que precisa dela (unit network/nsg):
    #   - regulus-public: 80/443 so da Cloudflare; 25565, 9987/udp, 30033 e 22
    #     (honeypot) do mundo;
    #   - mercurio-public: 80/443 do mundo (mercurio.vinny.dev.br, DNS-only);
    #   - danebola: sem NSG, so VCN.
    # A 6443 (API do k3s) e a 62222 (SSH) so respondem pela VCN; de fora, tunel
    # do OCI Bastion.
  ]
}
