import Foundation

@main
struct UnifiedPostingMergeTest {
    static func main() throws {
        let primary = #"{"job":{"title":"工程师","description":"原始 JD","page_tags":["甲"]},"company":{"name":"示例..."},"future":{"left":"保留","shared":"旧值"}}"#
        let secondary = #"{"job":{"title":"工程师","description":"不同 JD","salary_text":"10-20K","page_tags":["乙"]},"company":{"name":"示例科技有限公司"},"future":{"right":42,"shared":"新值"}}"#
        let result = try UnifiedPostingMerge.merge(primary: primary, secondary: secondary)
        let object = try JSONSerialization.jsonObject(with: Data(result.postingJSON.utf8)) as! [String: Any]
        let company = object["company"] as! [String: Any]
        let job = object["job"] as! [String: Any]
        let future = object["future"] as! [String: Any]
        precondition(company["name"] as? String == "示例科技有限公司")
        precondition(job["description"] as? String == "原始 JD" && job["salary_text"] as? String == "10-20K")
        precondition(future["left"] as? String == "保留" && future["right"] as? Int == 42)
        precondition(Set(result.conflicts.map(\.path)) == Set(["/company/name", "/job/description", "/job/page_tags", "/job/salary_text", "/future/shared", "/future/right"]))
        let escaped = try UnifiedPostingMerge.merge(primary: #"{"a.b":1,"a/b":2,"a~b":3}"#, secondary: #"{"a.b":4,"a/b":5,"a~b":6}"#)
        precondition(Set(escaped.conflicts.map(\.path)) == Set(["/a.b", "/a~1b", "/a~0b"]))
        let nulls = try UnifiedPostingMerge.merge(primary: #"{"one":"value","two":""}"#, secondary: #"{"one":null,"two":null}"#)
        precondition(Set(nulls.conflicts.map(\.path)) == Set(["/one", "/two"]))
        precondition(nulls.conflicts.allSatisfy { $0.secondaryJSON == "null" })
        let reversed = try UnifiedPostingMerge.merge(primary: secondary, secondary: primary)
        let reversedObject = try JSONSerialization.jsonObject(with: Data(reversed.postingJSON.utf8)) as! [String: Any]
        precondition((reversedObject["company"] as! [String: Any])["name"] as? String == "示例科技有限公司")
        let repeated = try UnifiedPostingMerge.merge(primary: primary, secondary: secondary)
        precondition(repeated == result)
        do {
            _ = try UnifiedPostingMerge.merge(primary: "not-json", secondary: secondary)
            fatalError("Invalid JSON must fail")
        } catch UnifiedPostingMergeError.invalidJSON { }
        print("Unified Posting merge tests passed")
    }
}
