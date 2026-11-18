//
//  SafariWebExtensionHandler.swift
//  JobPipelineSafariExtension
//
//  JobPipeline Safari extension request handler.
//

import SafariServices

class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling {

    func beginRequest(with context: NSExtensionContext) {
        guard let item = context.inputItems.first as? NSExtensionItem,
              let message = item.userInfo?[SFExtensionMessageKey] else {
            context.completeRequest(returningItems: nil, completionHandler: nil)
            return
        }
        let response = NSExtensionItem()
        response.userInfo = [ SFExtensionMessageKey: [ "ok": true ] ]

        context.completeRequest(returningItems: [response], completionHandler: nil)
    }

}
