terraform {
  backend "s3" {
    bucket = "terraforma-bucket.tf"
    key    = "eks/terraform.tfstate"
    region = "us-east-1"
  }
}