import Contacts
import Foundation

/// The Contacts service's tools for groups.
///
/// Creating, renaming, deleting, and changing members are writes,
/// so they run only while "Allow writes" is on for Contacts (see `ServiceWrites`).
/// `contacts_list` lists a group's members.
extension ContactsService {
    @ToolBuilder var groupTools: [Tool] {
        Tool(
            name: "contacts_groups_list",
            description:
                "List the groups in Contacts, with each group's identifier, name, account, and number of members. Pass a group's identifier as group to contacts_list to list its members.",
            inputSchema: .object(
                properties: [:],
                additionalProperties: false
            ),
            annotations: .init(
                title: "List Contact Groups",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { _ in
            try await self.runContactStore {
                let containers = try self.contactStore.containers(matching: nil)
                return try containers.flatMap { container in
                    let groups = try self.contactStore.groups(
                        matching: CNGroup.predicateForGroupsInContainer(withIdentifier: container.identifier)
                    )
                    return try groups.map { group in
                        var fields = Self.fields(of: group)
                        fields["account"] = .string(container.name)
                        fields["memberCount"] = .int(try self.memberIdentifiers(of: group).count)
                        return Value.object(fields)
                    }
                }
            }
        }

        Tool(
            name: "contacts_groups_create",
            description: "Create a group in Contacts, in the default account unless account names another.",
            inputSchema: .object(
                properties: [
                    "name": .string(description: "Name of the new group"),
                    "account": .string(
                        description: "Name of the Contacts account for the group, as contacts_groups_list reports it"
                    ),
                ],
                required: ["name"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Create Contact Group",
                readOnlyHint: false,
                destructiveHint: false,
                openWorldHint: false
            )
        ) { arguments in
            let name = try Self.name(arguments["name"])
            let accountName: String?
            switch arguments["account"] {
            case nil: accountName = nil
            case .string(let account): accountName = account
            default: throw ContactsInputError(message: "account must be a string.")
            }
            return try await self.runContactStore {
                let container = try accountName.map(self.container(named:)) ?? self.defaultContainer()
                let group = CNMutableGroup()
                group.name = name
                let saveRequest = CNSaveRequest()
                saveRequest.add(group, toContainerWithIdentifier: container.identifier)
                try self.contactStore.execute(saveRequest)
                var fields = Self.fields(of: group)
                fields["account"] = .string(container.name)
                return Value.object(fields)
            }
        }

        Tool(
            name: "contacts_groups_rename",
            description: "Rename a group in Contacts.",
            inputSchema: .object(
                properties: [
                    "identifier": .string(description: "Identifier of the group, as contacts_groups_list returns it"),
                    "name": .string(description: "New name for the group"),
                ],
                required: ["identifier", "name"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Rename Contact Group",
                readOnlyHint: false,
                destructiveHint: true,
                idempotentHint: true,
                openWorldHint: false
            )
        ) { arguments in
            let identifier = try Self.identifier(arguments["identifier"], of: "group")
            let name = try Self.name(arguments["name"])
            return try await self.runContactStore {
                let group = try self.mutableGroup(identifier)
                group.name = name
                let saveRequest = CNSaveRequest()
                saveRequest.update(group)
                try self.contactStore.execute(saveRequest)
                return Value.object(Self.fields(of: group))
            }
        }

        Tool(
            name: "contacts_groups_delete",
            description:
                "Delete a group in Contacts. Its members stay in Contacts; only the group goes. This cannot be undone.",
            inputSchema: .object(
                properties: [
                    "identifier": .string(
                        description: "Identifier of the group to delete, as contacts_groups_list returns it"
                    )
                ],
                required: ["identifier"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Delete Contact Group",
                readOnlyHint: false,
                destructiveHint: true,
                idempotentHint: true,
                openWorldHint: false
            )
        ) { arguments in
            let identifier = try Self.identifier(arguments["identifier"], of: "group")
            return try await self.runContactStore {
                let saveRequest = CNSaveRequest()
                saveRequest.delete(try self.mutableGroup(identifier))
                try self.contactStore.execute(saveRequest)
                return Value.object([
                    "deleted": .bool(true),
                    "identifier": .string(identifier),
                ])
            }
        }

        Tool(
            name: "contacts_groups_add_members",
            description:
                "Add contacts to a group in Contacts. All of them are added in one save, or none are. A contact already in the group stays in it once.",
            inputSchema: .object(
                properties: [
                    "identifier": .string(description: "Identifier of the group, as contacts_groups_list returns it"),
                    "contacts": .array(
                        description: "Identifiers of the contacts to add",
                        items: .string(),
                        minItems: 1
                    ),
                ],
                required: ["identifier", "contacts"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Add Contacts to Group",
                readOnlyHint: false,
                destructiveHint: false,
                idempotentHint: true,
                openWorldHint: false
            )
        ) { arguments in
            try await self.addMembers(arguments)
        }

        Tool(
            name: "contacts_groups_remove_members",
            description:
                "Remove contacts from a group in Contacts. The contacts stay in Contacts. Removing goes through the Contacts app, which asks the person to allow iMCP to control it the first time.",
            inputSchema: .object(
                properties: [
                    "identifier": .string(description: "Identifier of the group, as contacts_groups_list returns it"),
                    "contacts": .array(
                        description: "Identifiers of the contacts to remove",
                        items: .string(),
                        minItems: 1
                    ),
                ],
                required: ["identifier", "contacts"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Remove Contacts from Group",
                readOnlyHint: false,
                destructiveHint: true,
                idempotentHint: true,
                openWorldHint: false
            )
        ) { arguments in
            try await self.removeMembers(arguments)
        }
    }

    private func addMembers(_ arguments: [String: Value]) async throws -> Value {
        let identifier = try Self.identifier(arguments["identifier"], of: "group")
        let contactIdentifiers = try Self.contactIdentifiers(arguments["contacts"])
        return try await runContactStore {
            let group = try self.group(identifier)
            let saveRequest = CNSaveRequest()
            for contactIdentifier in contactIdentifiers {
                saveRequest.addMember(try self.mutableContact(contactIdentifier), to: group)
            }
            try self.contactStore.execute(saveRequest)
            return try self.membershipValue(of: group)
        }
    }

    /// Removes members through the Contacts app's scripting interface.
    ///
    /// On macOS, `CNSaveRequest.removeMember(_:from:)` saves without an error and leaves the contact in the group
    /// (seen on macOS 26.5, and reported for 14.6 and 15.1 at https://developer.apple.com/forums/thread/769120).
    /// Contacts scripting uses the same identifiers.
    /// Membership is read back afterwards, so a removal that didn't happen is an error, not a success.
    private func removeMembers(_ arguments: [String: Value]) async throws -> Value {
        let identifier = try Self.identifier(arguments["identifier"], of: "group")
        let contactIdentifiers = try Self.contactIdentifiers(arguments["contacts"])
        try await runContactStore {
            _ = try self.group(identifier)
            for contactIdentifier in contactIdentifiers {
                _ = try self.mutableContact(contactIdentifier)
            }
        }

        do {
            _ = try await NSAppleScript.execute(
                Self.removeMembersScript,
                calling: .init("removeMembers", [.string(identifier), .strings(contactIdentifiers)])
            )
        } catch let error as NSAppleScript.ExecutionError {
            if error.number == Int(errAEEventNotPermitted) {
                throw ContactsInputError(
                    message:
                        "iMCP isn't allowed to control Contacts, which removing group members needs. Allow it in System Settings > Privacy & Security > Automation. Nothing was removed."
                )
            }
            throw ContactsInputError(message: "Contacts reported an error: \(error.message)")
        }

        return try await runContactStore {
            let group = try self.group(identifier)
            let remaining = try self.memberIdentifiers(of: group).intersection(contactIdentifiers)
            guard remaining.isEmpty else {
                throw ContactsInputError(
                    message:
                        "Contacts still lists \(remaining.sorted().joined(separator: ", ")) in the group after the removal."
                )
            }
            return try self.membershipValue(of: group)
        }
    }

    static let removeMembersScript = """
        on removeMembers(groupID, personIDs)
            tell application "Contacts"
                set theGroup to group id groupID
                repeat with personID in personIDs
                    remove (person id (personID as text)) from theGroup
                end repeat
                save
            end tell
        end removeMembers
        """

    private func defaultContainer() throws -> CNContainer {
        let identifier = contactStore.defaultContainerIdentifier()
        let containers = try contactStore.containers(
            matching: CNContainer.predicateForContainers(withIdentifiers: [identifier])
        )
        guard let container = containers.first else {
            throw ContactsInputError(message: "Contacts has no default account. Pass account.")
        }
        return container
    }

    /// The Contacts account with a name. Call it on the contact store's queue.
    private func container(named name: String) throws -> CNContainer {
        let containers = try contactStore.containers(matching: nil)
        let matches = containers.filter { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }
        switch matches.count {
        case 1: return matches[0]
        case 0:
            let names = containers.map(\.name).sorted().joined(separator: ", ")
            throw ContactsInputError(message: "No Contacts account is named \"\(name)\". Accounts: \(names).")
        default:
            throw ContactsInputError(
                message:
                    "\(matches.count) Contacts accounts are named \"\(name)\". Leave account out to use the default."
            )
        }
    }

    /// The group with an identifier. Call it on the contact store's queue.
    func group(_ identifier: String) throws -> CNGroup {
        let groups = try contactStore.groups(matching: CNGroup.predicateForGroups(withIdentifiers: [identifier]))
        guard let group = groups.first else {
            throw ContactsInputError(message: "No group has the identifier \(identifier).")
        }
        return group
    }

    private func mutableGroup(_ identifier: String) throws -> CNMutableGroup {
        guard let group = try group(identifier).mutableCopy() as? CNMutableGroup else {
            throw ContactsInputError(message: "The group \(identifier) can't be changed.")
        }
        return group
    }

    private func memberIdentifiers(of group: CNGroup) throws -> Set<String> {
        let request = CNContactFetchRequest(keysToFetch: [CNContactIdentifierKey as CNKeyDescriptor])
        request.predicate = CNContact.predicateForContactsInGroup(withIdentifier: group.identifier)
        var identifiers: Set<String> = []
        try contactStore.enumerateContacts(with: request) { contact, _ in identifiers.insert(contact.identifier) }
        return identifiers
    }

    private func membershipValue(of group: CNGroup) throws -> Value {
        var fields = Self.fields(of: group)
        fields["memberCount"] = .int(try memberIdentifiers(of: group).count)
        return Value.object(fields)
    }

    private static func fields(of group: CNGroup) -> [String: Value] {
        [
            "identifier": .string(group.identifier),
            "name": .string(group.name),
        ]
    }

    private static func name(_ value: Value?) throws -> String {
        guard case .string(let name) = value, !name.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw ContactsInputError(message: "name must be a non-empty string.")
        }
        return name
    }

    private static func identifier(_ value: Value?, of kind: String) throws -> String {
        guard case .string(let identifier) = value, !identifier.isEmpty else {
            throw ContactsInputError(message: "identifier must be a \(kind) identifier.")
        }
        return identifier
    }

    /// The contact identifiers of a `contacts` argument, each once, in order.
    static func contactIdentifiers(_ value: Value?) throws -> [String] {
        guard case .array(let values) = value, !values.isEmpty else {
            throw ContactsInputError(message: "contacts must be a non-empty array of contact identifiers.")
        }
        var seen: Set<String> = []
        return try values.compactMap { value in
            guard case .string(let identifier) = value, !identifier.isEmpty else {
                throw ContactsInputError(message: "contacts must hold contact identifiers, as strings.")
            }
            return seen.insert(identifier).inserted ? identifier : nil
        }
    }
}
