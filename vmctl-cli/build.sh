#!/bin/bash

cd ~/Workspace/brad-x/vmctl/vmctl-cli
swift build -c release
cp .build/release/vmctl .build/release/vmctl-cli
