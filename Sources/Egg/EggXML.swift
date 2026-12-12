// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
//
//  EggXML.swift
//  聊天彩蛋配置 egg.xml 的读写：解析成节点树，改完再整份写回。
//  不认识的节点（比如活动彩蛋的 LuckyBag）原样保留，只有被编辑的部分会变。
//

import Foundation

final class EggNode {
    var name: String
    var attributes: [(key: String, value: String)]
    var children: [EggNode] = []
    /// 只含文本的元素的内容；有子元素时为 nil。
    var text: String?

    init(_ name: String, attributes: [(key: String, value: String)] = [], text: String? = nil) {
        self.name = name
        self.attributes = attributes
        self.text = text
    }

    func attribute(_ key: String) -> String? {
        attributes.first { $0.key == key }?.value
    }

    func setAttribute(_ key: String, _ value: String?) {
        if let value {
            if let index = attributes.firstIndex(where: { $0.key == key }) {
                attributes[index].value = value
            } else {
                attributes.append((key, value))
            }
        } else {
            attributes.removeAll { $0.key == key }
        }
    }

    func child(_ name: String) -> EggNode? {
        children.first { $0.name == name }
    }

    func children(named name: String) -> [EggNode] {
        children.filter { $0.name == name }
    }

    /// 设置或删除只含文本的子元素；新加的放在最后。
    func setChildText(_ name: String, _ value: String?) {
        if let value {
            if let node = child(name) { node.text = value } else { children.append(EggNode(name, text: value)) }
        } else {
            children.removeAll { $0.name == name }
        }
    }
}

enum EggXML {
    static func parse(_ data: Data) -> EggNode? {
        let delegate = Builder()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse() else { return nil }
        return delegate.root
    }

    static func serialize(_ root: EggNode) -> Data {
        var out = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n"
        write(root, depth: 0, into: &out)
        return Data(out.utf8)
    }

    private static func write(_ node: EggNode, depth: Int, into out: inout String) {
        let indent = String(repeating: "    ", count: depth)
        out += indent + "<" + node.name
        for attribute in node.attributes {
            out += " \(attribute.key)=\"\(escape(attribute.value))\""
        }
        if !node.children.isEmpty {
            out += ">\n"
            for child in node.children { write(child, depth: depth + 1, into: &out) }
            out += indent + "</\(node.name)>\n"
        } else if let text = node.text {
            out += ">" + cdata(text) + "</\(node.name)>\n"
        } else {
            out += "></\(node.name)>\n"
        }
    }

    private static func cdata(_ text: String) -> String {
        "<![CDATA[" + text.replacingOccurrences(of: "]]>", with: "]]]]><![CDATA[>") + "]]>"
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private final class Builder: NSObject, XMLParserDelegate {
        var root: EggNode?
        private var stack: [EggNode] = []
        private var buffer = ""

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String] = [:]) {
            let node = EggNode(name, attributes: Self.ordered(attributes))
            stack.last?.children.append(node)
            if root == nil { root = node }
            stack.append(node)
            buffer = ""
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            buffer += string
        }

        func parser(_ parser: XMLParser, foundCDATA block: Data) {
            buffer += String(decoding: block, as: UTF8.self)
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            guard let node = stack.popLast() else { return }
            if node.children.isEmpty, !buffer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                node.text = buffer
            }
            buffer = ""
        }

        /// XMLParser 给的属性没有顺序，按官方文件的习惯排一下，方便对照。
        private static let order = ["name", "reportType", "BeginDate", "EndDate", "BeginTimeInterval", "EndTimeInterval",
                                    "lang", "fileName", "viewcount", "minSize", "maxSize", "min", "max"]

        private static func ordered(_ attributes: [String: String]) -> [(key: String, value: String)] {
            attributes.sorted { lhs, rhs in
                let l = order.firstIndex(of: lhs.key) ?? order.count, r = order.firstIndex(of: rhs.key) ?? order.count
                return l != r ? l < r : lhs.key < rhs.key
            }.map { ($0.key, $0.value) }
        }
    }
}
