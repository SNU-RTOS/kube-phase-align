GO ?= go

.PHONY: test generate build docker-build
test:
	$(GO) test ./...
generate:
	$(GO) run sigs.k8s.io/controller-tools/cmd/controller-gen@v0.18.0 object paths=./api/v1alpha1
	$(GO) run sigs.k8s.io/controller-tools/cmd/controller-gen@v0.18.0 crd paths=./api/v1alpha1 output:crd:artifacts:config=config/crd/bases
build:
	$(GO) build -o bin/manager ./cmd/main.go
docker-build:
	docker build -t rtacc-control-plane:task-api-v2 .
