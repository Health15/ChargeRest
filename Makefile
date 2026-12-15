# Builds and tests the ChargeRest service from this source.
#   make           build build/chargerestd and run the charging policy tests
#   make verify    compare the build with the installed service (see README)
all: daemon test

include service.mk
