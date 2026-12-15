terraform {
  backend "s3" {
    key          = "aws/persistent.tfstate"
    region       = "ap-northeast-2"
    encrypt      = true
    use_lockfile = true
  }
}
