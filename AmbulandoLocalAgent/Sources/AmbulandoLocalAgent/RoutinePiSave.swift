import Foundation

extension RoutineExpectedData {
    func responsePrompt(_ prompt: String) throws -> String {
        let schema = String(decoding: try JSONEncoder().encode(effectiveSchema()), as: UTF8.self)
        return """
        \(prompt)

        Return exactly one JSON object with a nonempty string "result" and an object "data".
        The host saves data automatically. The data object must match this JSON schema:
        \(schema)
        """
    }

    func checked(_ reply: RoutineResult, step: String) throws -> RoutineResult {
        guard effectiveValidate else { return reply }
        let value = try JSONSerialization.jsonObject(with: reply.data, options: .fragmentsAllowed)
        let errors = try RoutineSchemaValidator.validate(data: value, against: self)
        guard errors.isEmpty else {
            throw RoutineStepFailure(step: step, code: "validation_failed",
                message: "The agent response did not match the expected data.",
                fatalAuthority: false, partial: reply.result, partialData: reply.data, validationErrors: errors)
        }
        return reply
    }
}
