# GitOPS_infra

Terraform code that builds an Amazon EKS cluster, plus the files needed to run Argo CD on it behind an HTTPS load balancer.

This is one of three repositories that make up a full GitOps pipeline for the **vProfile** Java application:

| Repository | What it does |
|---|---|
| **GitOPS_infra** (this one) | Builds the AWS network, EKS cluster and storage driver |
| [GitOPS_app](https://github.com/esteemyourself084-cloud/GitOPS_app) | Application code and the CI/CD pipeline |
| [GitOPS_helm](https://github.com/esteemyourself084-cloud/GitOPS_helm) | Helm chart that Argo CD deploys |

## How it fits together

```mermaid
flowchart LR
    dev[Developer] -->|pull request, merge| app[GitOPS_app]
    app -->|build and push image| ecr[Amazon ECR]
    app -->|update image tag| helm[GitOPS_helm]
    infra[GitOPS_infra] -->|terraform apply| eks
    subgraph eks[Amazon EKS]
        argo[Argo CD] -->|sync| vpro[vProfile app]
    end
    helm -->|watched by| argo
    ecr -->|pull image| vpro
    user[User] -->|HTTPS| alb[AWS load balancer]
    alb --> vpro
```

The finished result, with Argo CD running the application on this cluster:

![Argo CD showing the vprofile application as Healthy and Synced](https://raw.githubusercontent.com/esteemyourself084-cloud/GitOPS_helm/main/docs/images/argocd-healthy.png)

## What Terraform creates

- A VPC (`10.0.0.0/16`) with two public subnets in two availability zones, an internet gateway and a route table
- An EKS cluster and a managed node group (one `t3.large` by default, up to two)
- IAM roles for the cluster and the nodes
- An OIDC provider, so pods can use IAM roles without stored AWS keys (IRSA)
- The EBS CSI driver add-on with its own IAM role, so the database can have a persistent disk

State is stored in an S3 bucket.

## Files

```text
vprofile-infra/
├── main.tf               Network, IAM, EKS cluster, nodes and EBS driver
├── variables.tf          Region, names, sizes and CIDR ranges
├── outputs.tf            Cluster name, endpoint and ARN
├── backend.tf            S3 remote state
├── iam_policy.json       IAM policy for the AWS Load Balancer Controller
└── argocd-ingress.yaml   HTTPS address for Argo CD
```

## Before you start

- An AWS account, with the AWS CLI signed in
- Terraform, kubectl, Helm and eksctl
- An S3 bucket for state. Change the bucket name in `backend.tf` to your own
- A domain, and an ACM certificate for it in the same region as the cluster

> **Cost:** the EKS control plane, EC2 node, disks and load balancers are all charged while they exist. Remove everything when you are finished (see [Clean up](#clean-up)).

## Set up

### 1. Build the cluster

```bash
cd vprofile-infra
terraform init
terraform plan
terraform apply
aws eks update-kubeconfig --name vprofile-eks-cluster --region us-east-1
kubectl get nodes
```

### 2. Install the AWS Load Balancer Controller

```bash
export ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
export VPC_ID=$(aws eks describe-cluster --name vprofile-eks-cluster --region us-east-1 \
  --query "cluster.resourcesVpcConfig.vpcId" --output text)

aws iam create-policy \
  --policy-name AWSLoadBalancerControllerIAMPolicy \
  --policy-document file://iam_policy.json

eksctl create iamserviceaccount \
  --cluster vprofile-eks-cluster \
  --region us-east-1 \
  --namespace kube-system \
  --name aws-load-balancer-controller \
  --attach-policy-arn arn:aws:iam::${ACCOUNT_ID}:policy/AWSLoadBalancerControllerIAMPolicy \
  --approve

helm repo add eks https://aws.github.io/eks-charts
helm repo update
helm upgrade --install aws-load-balancer-controller eks/aws-load-balancer-controller \
  -n kube-system \
  --set clusterName=vprofile-eks-cluster \
  --set serviceAccount.create=false \
  --set serviceAccount.name=aws-load-balancer-controller \
  --set region=us-east-1 \
  --set vpcId=${VPC_ID}
```

### 3. Install Argo CD

Put your own hostname and certificate ARN in `argocd-ingress.yaml` first.

```bash
helm repo add argo https://argoproj.github.io/argo-helm
helm upgrade --install argocd argo/argo-cd --version 9.5.2 -n argocd --create-namespace
kubectl apply -f argocd-ingress.yaml
kubectl get ingress -n argocd
```

Create a CNAME record in your DNS that points your Argo CD hostname to the load balancer address shown. Then get the first admin password:

```bash
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath="{.data.password}" | base64 -d
```

Change that password after the first login. To deploy the application, follow the [GitOPS_helm README](https://github.com/esteemyourself084-cloud/GitOPS_helm#deploy-with-argo-cd).

## Troubleshooting: database stuck on Pending

**What happened:** logging in to the application failed with "User Not Found". The database pod was `Pending` because its disk had never been created.

**How it was found:** `kubectl describe pvc -n vprofile` showed `AuthFailure: AWS was not able to validate the provided access credentials` from the EBS CSI driver.

**Cause:** Terraform had replaced the driver's IAM role, but the running driver pods still held credentials from the deleted role.

**Fix:** restart the driver so it picks up the new role.

```bash
kubectl rollout restart deployment ebs-csi-controller -n kube-system
```

The disk was then created and the claim changed to `Bound`.

## Clean up

Kubernetes creates the load balancers and the database disk, so Terraform does not know about them. Remove them first or `terraform destroy` can get stuck on the VPC. **This deletes the database.**

```bash
argocd app delete vprofile --cascade --grpc-web
kubectl get ingress,pvc -n vprofile        # wait until both are gone
kubectl delete -f argocd-ingress.yaml
eksctl delete iamserviceaccount --cluster vprofile-eks-cluster --region us-east-1 \
  --namespace kube-system --name aws-load-balancer-controller
terraform destroy
```

If you attached extra policies to the node role by hand, detach them before `terraform destroy`.

## Possible improvements

- Move the nodes to private subnets behind a NAT gateway
- Turn on state locking for the S3 backend
- Run `terraform plan` automatically on pull requests
- Install the load balancer controller and Argo CD with Terraform too
- Add monitoring with Prometheus and Grafana

## Credits

Built while following a DevOps course that uses the vProfile sample application.
