#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
swiftc -parse-as-library -swift-version 5 -emit-module -emit-object -whole-module-optimization -module-name MinimuxerCommon \
  -emit-module-path "$tmp/MinimuxerCommon.swiftmodule" -o "$tmp/Common.o" \
  Common/PairingProtocol.swift Common/MinimuxerConstants.swift
swiftc -parse-as-library -swift-version 5 -package-name MinimuxerGateway -I "$tmp" -o "$tmp/regression" \
  "$tmp/Common.o" DeviceGateway/BaseDeviceGateway.swift DeviceGateway/GatewayConnectionConfiguration.swift \
  DeviceGateway/NativeOperationCompletion.swift DeviceGateway/DeviceGatewayError.swift DeviceGateway/DeviceGatewayLogging.swift \
  Sources/Services/RemoteEndpointPolicy.swift scripts/RemoteEndpointRegression.swift
"$tmp/regression"
