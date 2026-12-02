package stury

import model_pkg "stury:lib/schema/model"

// Typed model compilation, versioned document migrations, schema compatibility checks,
// and declarative named schema validators (`x-stury-validators`) backed by `stury:lib/schema/model`.

// Core typed model types and entry points.
Model :: model_pkg.Model
Model_Registry :: model_pkg.Registry
Model_Error :: model_pkg.Error
Model_Compile_Options :: model_pkg.Compile_Options
model_register :: model_pkg.register
model_compile :: model_pkg.compile
model_compile_with_opts :: model_pkg.compile_with_opts
model_load_document :: model_pkg.load_document
model_dump_document :: model_pkg.dump_document
model_registry_destroy :: model_pkg.registry_destroy
model_error_destroy :: model_pkg.error_destroy

// Versioned migration plans and schema compatibility checks.
Migration_Plan :: model_pkg.Migration_Plan
Migration_Result :: model_pkg.Migration_Result
Migrate_Opts :: model_pkg.Migrate_Opts
Overlay_Migrate_Proc :: model_pkg.Overlay_Migrate_Proc
Doc_Migrate_Proc :: model_pkg.Doc_Migrate_Proc
Version_Extract_Proc :: model_pkg.Version_Extract_Proc
Versioned_Model :: model_pkg.Versioned_Model
Schema_Compat :: model_pkg.Schema_Compat

migration_plan_init :: model_pkg.migration_plan_init
migration_plan_destroy :: model_pkg.migration_plan_destroy
migration_plan_validate :: model_pkg.migration_plan_validate
set_version_extractor :: model_pkg.set_version_extractor
register_migration :: model_pkg.register_migration
register_version_schema :: model_pkg.register_version_schema
register_version_model :: model_pkg.register_version_model
extract_document_version :: model_pkg.extract_document_version
migrate_document :: model_pkg.migrate_document
versioned_load_document :: model_pkg.versioned_load_document
check_schema_compat :: model_pkg.check_schema_compat
check_version_compat :: model_pkg.check_version_compat
verify_migration_plan_compat :: model_pkg.verify_migration_plan_compat
schema_compat_destroy :: model_pkg.schema_compat_destroy

// Declarative named validators and JSON Schema `x-stury-validators` integration.
Validator_Registry :: model_pkg.Validator_Registry
Validator_Binding :: model_pkg.Validator_Binding
Schema_Validators :: model_pkg.Schema_Validators
Validator_Report :: model_pkg.Report
Named_Validator_Fn :: model_pkg.Named_Validator_Fn
Value_Validator_Fn :: model_pkg.Value_Validator_Fn

validator_registry_init :: model_pkg.validator_registry_init
validator_registry_destroy :: model_pkg.validator_registry_destroy
register_named_validator :: model_pkg.register_named_validator
validator_fail :: model_pkg.fail
validator_fail_at :: model_pkg.fail_at
model_validators :: model_pkg.model_validators
schema_document :: model_pkg.schema_document
extract_schema_validators :: model_pkg.extract_schema_validators
register_schema_validators :: model_pkg.register_schema_validators
validate_schema_validators :: model_pkg.validate_schema_validators
schema_validators_destroy :: model_pkg.schema_validators_destroy

@(private)
destroy_model_impl :: proc(m: ^Model($T)) {
	model_pkg.destroy(m)
}
