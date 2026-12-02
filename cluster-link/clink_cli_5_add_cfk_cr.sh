#!/usr/bin/env bash

echo "Adding CR for all non-internal topics so CFK tracks these resources."
bash ../scripts/import-topics-to-cr.sh
kubectl apply -f ./imported-kafkatopics.yaml
