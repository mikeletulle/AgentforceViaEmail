global class AgentforceEmailHandler implements Messaging.InboundEmailHandler {

    // ----------------------------------------------------------------------
    // Agentforce Invocable configuration
    // ----------------------------------------------------------------------

    // Fixed platform action type for Agentforce
    private static final String AGENT_ACTION_TYPE = 'generateAiAgentResponse';

    // Agent API Name from Setup → Agents
    private static final String AGENT_API_NAME = 'Copilot_for_Salesforce';

    // User-facing label that appears in the email subject
    private static final String CONVERSATION_ID_LABEL = 'Conversation Id';

    // Email Service address (where users send their emails)
    private static final String EMAIL_SERVICE_ADDRESS =
        'emailagentdemo@22ckp5dkph7m2itpfuenfkbuvsjsofxy36gdm1xqmbph5x6vhi.kz-tem4a2ar.na243.apex.salesforce.com';

    // Base Lightning domain to make agent-returned relative links clickable
    private static final String LIGHTNING_BASE_URL =
        'https://trailsignup-2f15e9372edb28.lightning.force.com';

    // Small holder for agent call results
    private class AgentConversationResult {
        String responseText;
        String sessionId;
    }

    // ----------------------------------------------------------------------
    // Inbound Email Entry Point
    // ----------------------------------------------------------------------

    global Messaging.InboundEmailResult handleInboundEmail(
        Messaging.InboundEmail email,
        Messaging.InboundEnvelope envelope
    ) {
        Messaging.InboundEmailResult result = new Messaging.InboundEmailResult();

        try {
            String senderEmail     = email.fromAddress;
            String originalSubject = email.subject;
            System.debug('AgentforceEmailHandler: Incoming email from ' + senderEmail);

            // 1. Pseudo-authenticate sender as a Salesforce User
            User senderUser = getAuthenticatedUser(senderEmail);
            if (senderUser == null) {
                System.debug('No active User found for email ' + senderEmail);

                sendResponseEmail(
                    senderEmail,
                    'We could not match your email address to an active Salesforce user. ' +
                    'Please use your corporate email address or contact your administrator.',
                    originalSubject,
                    null
                );
                result.success = true;
                return result;
            }

            // 2. Extract conversation id from subject if present: "(Conversation Id: XYZ123)"
            String subjectSessionId = extractSessionIdFromSubject(originalSubject);

            // 3. Normalize subject for storage (strip "Re:" prefixes and Conversation Id tag)
            String rootSubject = normalizeRootSubject(originalSubject);

            // 4. Extract a usable message body (prefer plain text)
            String userMessage;
            if (!String.isBlank(email.plainTextBody)) {
                userMessage = email.plainTextBody;
            } else if (!String.isBlank(email.htmlBody)) {
                userMessage = email.htmlBody;
            } else {
                userMessage = '(No body text found in email.)';
            }

            // 5. Find existing conversation session (per conversation) if Conversation Id is present
            Agent_Session__c existingSession = null;
            if (!String.isBlank(subjectSessionId)) {
                existingSession = findSessionForUserBySessionId(senderUser.Id, subjectSessionId);
            }

            // The session id we pass into the agent call:
            String sessionIdForCall = null;
            if (existingSession != null && !String.isBlank(existingSession.Session_Id__c)) {
                sessionIdForCall = existingSession.Session_Id__c;
            } else if (!String.isBlank(subjectSessionId)) {
                // No record yet, but we have an id in the subject – pass it through to the agent
                sessionIdForCall = subjectSessionId;
            }

            // 6. Call the Agentforce Agent via Invocable Action
            AgentConversationResult convo = invokeEmployeeAgent(
                userMessage,
                sessionIdForCall,
                senderUser
            );

            // Determine the effective session id (for continuity + subject tagging)
            String effectiveSessionId;
            if (!String.isBlank(convo.sessionId)) {
                effectiveSessionId = convo.sessionId;
            } else {
                // Fallback: if agent didn't return a new id, reuse what we passed in (if any)
                effectiveSessionId = sessionIdForCall;
            }

            // 7. Create or update the Agent_Session__c conversation + append transcript
            Agent_Session__c savedSession = saveOrUpdateSession(
                senderUser,
                existingSession,
                effectiveSessionId,
                senderEmail,
                rootSubject,
                userMessage,
                convo.responseText
            );

            // 8. Send response with user-friendly Conversation Id in subject
            sendResponseEmail(
                senderEmail,
                convo.responseText,
                originalSubject,
                savedSession != null ? savedSession.Session_Id__c : effectiveSessionId
            );

            result.success = true;

        } catch (AgentInvocationException aie) {
            // Bubble up so the email service run fails visibly
            throw aie;
        } catch (Exception e) {
            // Bubble up unexpected exceptions as well
            throw e;
        }

        return result;
    }

    // ----------------------------------------------------------------------
    // USER & SESSION HELPERS
    // ----------------------------------------------------------------------

    /**
     * Find an active User whose Email matches the inbound email address.
     */
    private User getAuthenticatedUser(String email) {
        if (String.isBlank(email)) return null;

        List<User> users = [
            SELECT Id, Email, Name, IsActive
            FROM User
            WHERE Email = :email
            AND IsActive = true
            LIMIT 1
        ];
        return users.isEmpty() ? null : users[0];
    }

    /**
     * Find an existing conversation (Agent_Session__c) for this user and sessionId.
     * We allow multiple records per user; we key this lookup on Session_Id__c.
     */
    private Agent_Session__c findSessionForUserBySessionId(Id userId, String sessionId) {
        if (userId == null || String.isBlank(sessionId)) return null;

        List<Agent_Session__c> sessions = [
            SELECT Id, User__c, Email__c, Session_Id__c, Subject__c, Transcript__c
            FROM Agent_Session__c
            WHERE User__c = :userId
            AND Session_Id__c = :sessionId
            LIMIT 1
        ];

        return sessions.isEmpty() ? null : sessions[0];
    }

    /**
     * Create or update the conversation record for this user + session.
     * - If existingSession is non-null, we append to its transcript.
     * - Otherwise, we create a new Agent_Session__c row.
     */
    private Agent_Session__c saveOrUpdateSession(
        User u,
        Agent_Session__c existingSession,
        String sessionId,
        String emailAddress,
        String rootSubject,
        String userMessage,
        String agentResponse
    ) {
        if (u == null) return null;

        Datetime now = Datetime.now();
        String timestamp = now.format(); // respect org locale

        String entry =
            timestamp + '\n' +
            'User: ' + userMessage + '\n' +
            'Agent: ' + agentResponse + '\n' +
            '---\n';

        Agent_Session__c sessionRecord;

        if (existingSession == null) {
            // New conversation for this user
            sessionRecord = new Agent_Session__c(
                User__c       = u.Id,
                Email__c      = emailAddress,
                Session_Id__c = sessionId,
                Subject__c    = rootSubject,
                Transcript__c = entry
            );
            insert sessionRecord;
        } else {
            // Update existing conversation
            sessionRecord = existingSession;

            if (!String.isBlank(sessionId)) {
                sessionRecord.Session_Id__c = sessionId;
            }
            if (String.isBlank(sessionRecord.Subject__c) && !String.isBlank(rootSubject)) {
                sessionRecord.Subject__c = rootSubject;
            }

            String currentTranscript = sessionRecord.Transcript__c;
            if (String.isBlank(currentTranscript)) {
                sessionRecord.Transcript__c = entry;
            } else {
                sessionRecord.Transcript__c = currentTranscript + '\n' + entry;
            }

            update sessionRecord;
        }

        return sessionRecord;
    }

    // ----------------------------------------------------------------------
    // AGENT INVOCATION
    // ----------------------------------------------------------------------

    /**
     * Call the Agentforce Agent via the platform Invocable.
     * Inputs:
     *   - userMessage (String)
     *   - sessionId (optional, String)
     * Outputs (expected):
     *   - sessionId (String)
     *   - agentResponse (String JSON) with shape: {"type":"Text","value":"..."}
     */
    private AgentConversationResult invokeEmployeeAgent(
        String userMessage,
        String sessionId,
        User senderUser
    ) {
        if (String.isBlank(userMessage)) {
            throw new AgentInvocationException('User message is empty.');
        }

        // createCustomAction(actionType, actionName)
        Invocable.Action action = Invocable.Action.createCustomAction(
            AGENT_ACTION_TYPE,   // 'generateAiAgentResponse'
            AGENT_API_NAME       // 'Copilot_for_Salesforce'
        );

        // Required input
        action.setInvocationParameter('userMessage', userMessage);

        // Existing session for continuity (if any)
        if (!String.isBlank(sessionId)) {
            action.setInvocationParameter('sessionId', sessionId);
        }

        // Optional: pass context if your Agent-topic/action expects it
        // action.setInvocationParameter('userId', senderUser.Id);
        // action.setInvocationParameter('userEmail', senderUser.Email);

        List<Invocable.Action.Result> results = action.invoke();
        if (results.isEmpty()) {
            throw new AgentInvocationException('Agent invocation returned no results.');
        }

        Invocable.Action.Result res = results[0];

        // ---- FAILURE PATH (success = false) ----
        if (!res.isSuccess()) {
            Map<String, Object> debugParams = res.getOutputParameters();
            System.debug(LoggingLevel.ERROR, 'Agent invocation failed. Raw result: ' + String.valueOf(res));
            System.debug(LoggingLevel.ERROR, 'Agent invocation failed. Output parameters: ' + String.valueOf(debugParams));
            throw new AgentInvocationException('Agent invocation failed. Check debug logs for details.');
        }

        // ---- SUCCESS PATH ----
        Map<String, Object> outputParams = res.getOutputParameters();
        if (outputParams == null) {
            throw new AgentInvocationException('Agent invocation succeeded but returned no output parameters.');
        }

        String newSessionId       = (String) outputParams.get('sessionId');
        String agentResponseJson  = (String) outputParams.get('agentResponse');

        String responseText;

        if (!String.isBlank(agentResponseJson)) {
            // Expected JSON: { "type": "Text", "value": "Hello ..." }
            Map<String, Object> jsonMap =
                (Map<String, Object>) JSON.deserializeUntyped(agentResponseJson);

            if (jsonMap != null && jsonMap.containsKey('value')) {
                Object val = jsonMap.get('value');
                if (val instanceof String) {
                    responseText = (String) val;
                } else {
                    responseText = 'The agent returned an unexpected response structure.';
                }
            } else {
                responseText = 'The agent response could not be parsed.';
            }
        } else {
            responseText = 'The agent did not return any response.';
        }

        // NEW: Rewrite any /lightning/... links to be fully qualified with your org domain
        responseText = rewriteLightningLinks(responseText);

        AgentConversationResult result = new AgentConversationResult();
        result.responseText = responseText;
        result.sessionId    = newSessionId;

        return result;
    }

    /**
     * Finds any relative Lightning paths like "/lightning/r/Opportunity/006.../view"
     * in the agent's response text and prefixes them with LIGHTNING_BASE_URL so that
     * email clients see them as clickable full URLs.
     *
     * Example:
     *   "/lightning/r/Opportunity/006.../view"
     * becomes
     *   "https://trailsignup-2f15e9372edb28.lightning.force.com/lightning/r/Opportunity/006.../view"
     */
    private String rewriteLightningLinks(String text) {
        if (String.isBlank(text)) {
            return text;
        }

        // Find all occurrences of "/lightning/..." up to whitespace or ')'
        Pattern p = Pattern.compile('/lightning/[^\\s\\)]*');
        Matcher m = p.matcher(text);

        Set<String> paths = new Set<String>();
        while (m.find()) {
            String path = m.group();
            paths.add(path);
        }

        // Replace each distinct path with a fully qualified URL
        for (String path : paths) {
            String fullUrl = LIGHTNING_BASE_URL + path;
            text = text.replace(path, fullUrl);
        }

        return text;
    }

    // ----------------------------------------------------------------------
    // SUBJECT / CONVERSATION ID HELPERS
    // ----------------------------------------------------------------------

    /**
     * Extracts the session id from a subject of the form:
     *   "... (Conversation Id: XYZ123)"
     */
    private String extractSessionIdFromSubject(String subject) {
        if (String.isBlank(subject)) return null;

        Pattern p = Pattern.compile('\\(' + CONVERSATION_ID_LABEL + ': ([^\\)]*)\\)');
        Matcher m = p.matcher(subject);
        if (m.find()) {
            return m.group(1);
        }
        return null;
    }

    /**
     * Strips any " (Conversation Id: XYZ)" suffix from the subject.
     */
    private String stripConversationIdTagFromSubject(String subject) {
        if (String.isBlank(subject)) return subject;

        Pattern p = Pattern.compile('\\s*\\(' + CONVERSATION_ID_LABEL + ': [^\\)]*\\)\\s*$');
        Matcher m = p.matcher(subject);
        return m.replaceAll('');
    }

    /**
     * Produce a "root" subject for storage (without "Re:" prefixes or Conversation Id tag).
     */
    private String normalizeRootSubject(String subject) {
        if (String.isBlank(subject)) {
            return 'Untitled Conversation';
        }

        String cleaned = stripConversationIdTagFromSubject(subject).trim();

        // Strip a leading "Re:" (case-insensitive) once
        if (cleaned.toLowerCase().startsWith('re:')) {
            cleaned = cleaned.substring(3).trim();
        }

        return String.isBlank(cleaned) ? 'Untitled Conversation' : cleaned;
    }

    // ----------------------------------------------------------------------
    // OUTBOUND EMAIL
    // ----------------------------------------------------------------------

    /**
     * Sends response email and appends user-friendly "Conversation Id" label to subject.
     * Reply-To is set to the Email Service address so replies come back into this handler.
     */
    private void sendResponseEmail(
        String toAddress,
        String body,
        String originalSubject,
        String sessionId
    ) {
        if (String.isBlank(toAddress)) return;

        Messaging.SingleEmailMessage mail = new Messaging.SingleEmailMessage();
        mail.setToAddresses(new String[] { toAddress });

        // Ensure replies go back to the email service, even if the visible From is the running user
        mail.setReplyTo(EMAIL_SERVICE_ADDRESS);

        String baseSubject;
        if (!String.isBlank(originalSubject)) {
            // Remove any existing Conversation Id tag to avoid duplicates
            String cleaned = stripConversationIdTagFromSubject(originalSubject).trim();

            // Ensure "Re:" prefix
            if (!cleaned.toLowerCase().startsWith('re:')) {
                baseSubject = 'Re: ' + cleaned;
            } else {
                baseSubject = cleaned;
            }
        } else {
            baseSubject = 'Response from Salesforce Agent';
        }

        // Append " (Conversation Id: XYZ)" if we have a session id
        if (!String.isBlank(sessionId)) {
            baseSubject += ' (' + CONVERSATION_ID_LABEL + ': ' + sessionId + ')';
        }

        mail.setSubject(baseSubject);
        mail.setPlainTextBody(body);

        Messaging.sendEmail(new Messaging.SingleEmailMessage[] { mail });
    }

    // ----------------------------------------------------------------------
    // CUSTOM EXCEPTION
    // ----------------------------------------------------------------------

    public class AgentInvocationException extends Exception {}
}
