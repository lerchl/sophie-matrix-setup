#!/bin/bash
until ping -c1 -W2 1.1.1.1 &>/dev/null; do
  sleep 2
done
