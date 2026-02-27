#!/bin/bash

RELEASE=$1

#git checkout -b ${RELEASE}

./build.sh

cd Release/$(ls -t Release | head -1)
zip -r vmctl-${RELEASE}.zip vmctl.app
shasum -a 256 vmctl-${RELEASE}.zip
