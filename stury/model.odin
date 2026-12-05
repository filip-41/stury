package stury

import model_pkg "stury:lib/schema/model"

// Typed model compilation, versioned document migrations, schema compatibility checks,
// and declarative named schema validators (`x-stury-validators`) backed by `stury:lib/schema/model`.

// Core typed model types and entry points.
Model :: model_pkg.Model
Model_Registry :: model_pkg.Registry
Model_Error :: model_pkg.Error
model_compile :: model_pkg.compile
model_compile_with_opts :: model_pkg.compile_with_opts
model_load_document :: model_pkg.load_document

// Versioned migration plans and schema compatibility checks.
Migration_Plan :: model_pkg.Migration_Plan
Versioned_Model :: model_pkg.Versioned_Model

migration_plan_init :: model_pkg.migration_plan_init
set_version_extractor :: model_pkg.set_version_extractor
register_migration :: model_pkg.register_migration
register_version_model :: model_pkg.register_version_model
migrate_document :: model_pkg.migrate_document
versioned_load_document :: model_pkg.versioned_load_document
check_schema_compat :: model_pkg.check_schema_compat
check_version_compat :: model_pkg.check_version_compat
verify_migration_plan_compat :: model_pkg.verify_migration_plan_compat

// Declarative named validators and JSON Schema `x-stury-validators` integration.
Validator_Registry :: model_pkg.Validator_Registry
Validator_Report :: model_pkg.Report

validator_registry_init :: model_pkg.validator_registry_init
register_named_validator :: model_pkg.register_named_validator
validator_fail :: model_pkg.fail
model_validators :: model_pkg.model_validators
schema_document :: model_pkg.schema_document
extract_schema_validators :: model_pkg.extract_schema_validators
register_schema_validators :: model_pkg.register_schema_validators
validate_schema_validators :: model_pkg.validate_schema_validators

@(private)
destroy_model_impl :: proc(m: ^Model($T)) {
	model_pkg.destroy(m)
}
