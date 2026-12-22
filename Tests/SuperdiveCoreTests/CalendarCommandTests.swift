import Foundation
import Testing
@testable import SuperdiveCore

/// The calendar's words, specs and answers. Now is Tuesday, 22 December 2026, 14:00 in Tallinn.
enum CalendarFixture {
    static let tallinn: Calendar = zone("Europe/Tallinn")
    static func zone(_ name: String) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: name)!
        calendar.firstWeekday = 2
        return calendar
    }
    static func date(_ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0, year: Int = 2026, in calendar: Calendar = tallinn) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }
    static let now = date(12, 22, 14)

    static func span(_ start: Date, _ end: Date) -> DateInterval { DateInterval(start: start, end: end) }
    static func day(_ month: Int, _ day: Int) -> DateInterval { span(date(month, day), date(month, day + 1)) }
    static func hour(_ start: Date) -> DateInterval { DateInterval(start: start, duration: 3600) }
}

private typealias F = CalendarFixture

@Suite struct CalendarPhraseTests {
    private func ask(_ text: String) -> CalendarCommand? { CalendarCommand.phrase(text, now: F.now, calendar: F.tallinn) }

    @Test(arguments: [
        ("what's on my calendar today", F.day(12, 22)),
        ("What’s on my calendar today?", F.day(12, 22)),
        ("what is on my calendar", F.day(12, 22)),
        ("what's on my calendar tomorrow", F.day(12, 23)),
        ("Hey Superdive, what's on my calendar on Friday?", F.day(12, 25)),
        ("can you tell me what's on my calendar tomorrow please", F.day(12, 23)),
        ("what do I have tomorrow", F.day(12, 23)),
        ("what meetings do I have today", F.day(12, 22)),
        ("do I have any meetings tomorrow", F.day(12, 23)),
        ("do I have anything on Friday", F.day(12, 25)),
        ("what's my schedule for the day after tomorrow", F.day(12, 24)),
        ("read my calendar for tomorrow", F.day(12, 23)),
        ("how does my day look", F.day(12, 22)),
        ("what's on my calendar this week", F.span(F.date(12, 22), F.date(12, 28))),
        ("what does my week look like", F.span(F.date(12, 22), F.date(12, 28))),
        ("what's on my calendar next week", F.span(F.date(12, 28), F.date(1, 4, year: 2027))),
        ("what do I have this weekend", F.span(F.date(12, 26), F.date(12, 28))),
        ("what's on my calendar tomorrow morning", F.span(F.date(12, 23), F.date(12, 23, 12))),
        ("what do I have on Friday afternoon", F.span(F.date(12, 25, 12), F.date(12, 25, 18))),
        ("what are my plans for tonight", F.span(F.date(12, 22, 18), F.date(12, 23))),
        ("do I have a meeting tomorrow at three", F.hour(F.date(12, 23, 15))),
    ])
    func englishDays(text: String, span: DateInterval) {
        #expect(ask(text) == CalendarCommand(.agenda(span, details: false)))
    }

    @Test(arguments: [
        ("mis mul täna kalendris on", F.day(12, 22)),
        ("mis mul kalendris on", F.day(12, 22)),
        ("Mis on mu kalendris homme?", F.day(12, 23)),
        ("mis mul homme on", F.day(12, 23)),
        ("mis koosolekud mul reedel on", F.day(12, 25)),
        ("kas mul on homme midagi", F.day(12, 23)),
        ("mis mul sel nädalal kalendris on", F.span(F.date(12, 22), F.date(12, 28))),
        ("mis mul järgmisel nädalal plaanis on", F.span(F.date(12, 28), F.date(1, 4, year: 2027))),
        ("mis mul nädalavahetusel on", F.span(F.date(12, 26), F.date(12, 28))),
        ("mis mul homme hommikul on", F.span(F.date(12, 23), F.date(12, 23, 12))),
        ("mis mul reede õhtul on", F.span(F.date(12, 25, 18), F.date(12, 26))),
        ("palun loe ette mis mul täna kalendris on", F.day(12, 22)),
    ])
    func estonianDays(text: String, span: DateInterval) {
        #expect(ask(text) == CalendarCommand(.agenda(span, details: false), language: .estonian))
    }

    @Test(arguments: [
        ("am I free tomorrow at three", F.hour(F.date(12, 23, 15)), CalendarCommand.Language.english),
        ("am I free tomorrow at 9:30", F.hour(F.date(12, 23, 9, 30)), .english),
        ("Am I busy on Friday?", F.day(12, 25), .english),
        ("am I free this afternoon", F.span(F.date(12, 22, 12), F.date(12, 22, 18)), .english),
        ("am I free in the evening", F.span(F.date(12, 22, 18), F.date(12, 23)), .english),
        ("am I free tomorrow at 8 in the evening", F.hour(F.date(12, 23, 20)), .english),
        ("am I free in an hour", F.hour(F.date(12, 22, 15)), .english),
        ("am I free now", F.hour(F.now), .english),
        ("am I free", F.hour(F.now), .english),
        ("kas ma olen homme kell kolm vaba", F.hour(F.date(12, 23, 15)), .estonian),
        ("kas olen reedel vaba", F.day(12, 25), .estonian),
        ("kas mul on homme kell 10 vaba aega", F.hour(F.date(12, 23, 10)), .estonian),
        ("olen ma homme vaba?", F.day(12, 23), .estonian),
    ])
    func whetherIAmFree(text: String, span: DateInterval, language: CalendarCommand.Language) {
        #expect(ask(text) == CalendarCommand(.free(span), language: language))
    }

    @Test(arguments: ["when is my next meeting", "When's my next appointment?", "what's my next meeting", "what time is my next meeting",
                      "what's next on my calendar"])
    func theNextOne(text: String) { #expect(ask(text) == CalendarCommand(.next)) }

    @Test(arguments: ["millal on mul järgmine koosolek", "millal mu järgmine kohtumine on", "mis on mu järgmine koosolek", "mis mul järgmisena kalendris on"])
    func theNextOneInEstonian(text: String) { #expect(ask(text) == CalendarCommand(.next, language: .estonian)) }

    @Test func myReminders() {
        #expect(ask("what are my reminders") == CalendarCommand(.reminders(until: nil)))
        #expect(ask("what are my reminders for today") == CalendarCommand(.reminders(until: F.date(12, 23))))
        #expect(ask("what reminders do I have this week") == CalendarCommand(.reminders(until: F.date(12, 28))))
        #expect(ask("mis meeldetuletused mul täna on") == CalendarCommand(.reminders(until: F.date(12, 23)), language: .estonian))
        #expect(ask("mis on mu meeldetuletused") == CalendarCommand(.reminders(until: nil), language: .estonian))
    }

    @Test(arguments: [
        ("remind me to call mum tomorrow at nine", "Call mum", Moment.at(F.date(12, 23, 9))),
        ("Remind me to call Mum tomorrow at nine.", "Call Mum", .at(F.date(12, 23, 9))),
        ("remind me in 20 minutes to check the oven", "Check the oven", .at(F.date(12, 22, 14, 20))),
        ("remind me to check the oven in 20 minutes", "Check the oven", .at(F.date(12, 22, 14, 20))),
        ("remind me tomorrow to call mum at nine", "Call mum", .at(F.date(12, 23, 9))),
        ("remind me at nine to water the plants tomorrow", "Water the plants", .at(F.date(12, 23, 9))),
        ("remind me at quarter to five to call mum", "Call mum", .at(F.date(12, 22, 16, 45))),
        ("remind me at ten to five to call mum", "Call mum", .at(F.date(12, 22, 16, 50))),
        ("remind me at ten to talk to Bob", "Talk to Bob", .at(F.date(12, 23, 10))),
        ("remind me to call mum at four", "Call mum", .at(F.date(12, 22, 16))),
        ("remind me on Friday to send the invoice", "Send the invoice", .on(CalendarDay(year: 2026, month: 12, day: 25))),
        ("remind me to buy milk and eggs tomorrow", "Buy milk and eggs", .on(CalendarDay(year: 2026, month: 12, day: 23))),
        ("remind me about the meeting at three", "The meeting", .at(F.date(12, 22, 15))),
        ("remind me to move the Friday meeting tomorrow at nine", "Move the Friday meeting", .at(F.date(12, 23, 9))),
        ("set a reminder to pay the rent on Friday at 10am", "Pay the rent", .at(F.date(12, 25, 10))),
        ("set a reminder for tomorrow at nine to pay the rent", "Pay the rent", .at(F.date(12, 23, 9))),
        ("could you please remind me to take my pills tonight at eight", "Take my pills", .at(F.date(12, 22, 20))),
    ])
    func remindMe(text: String, title: String, due: Moment) {
        #expect(ask(text) == CalendarCommand(.reminder(ReminderDraft(title: title, due: due))))
    }

    @Test(arguments: [
        ("tuleta mulle homme kell üheksa meelde emale helistada", "Emale helistada", Moment.at(F.date(12, 23, 9))),
        ("tuleta mulle meelde emale helistada homme kell üheksa", "Emale helistada", .at(F.date(12, 23, 9))),
        ("Tuleta mulle meelde homme kell üheksa Annale helistada", "Annale helistada", .at(F.date(12, 23, 9))),
        ("tuleta mulle homme meelde emale helistada kell üheksa", "Emale helistada", .at(F.date(12, 23, 9))),
        ("tuleta mulle 20 minuti pärast meelde ahju vaadata", "Ahju vaadata", .at(F.date(12, 22, 14, 20))),
        ("tuleta meelde, et pean arve maksma reedel", "Pean arve maksma", .on(CalendarDay(year: 2026, month: 12, day: 25))),
        ("tuleta mulle homme kell 9 meelde reede aruanne saata", "Reede aruanne saata", .at(F.date(12, 23, 9))),
        ("lisa meeldetuletus osta piima homme kell 18", "Osta piima", .at(F.date(12, 23, 18))),
        ("kas sa saaksid lisada meeldetuletus osta piima homme kell 18", "Osta piima", .at(F.date(12, 23, 18))),
    ])
    func tuletaMeelde(text: String, title: String, due: Moment) {
        #expect(ask(text) == CalendarCommand(.reminder(ReminderDraft(title: title, due: due)), language: .estonian))
    }

    /// Days, weeks and months from now, and the parts of a day, are read like any other time.
    @Test(arguments: [
        ("remind me to call the doctor in 3 days", "Call the doctor", Moment.on(CalendarDay(year: 2026, month: 12, day: 25)), CalendarCommand.Language.english),
        ("remind me to renew my passport in two weeks", "Renew my passport", .on(CalendarDay(year: 2027, month: 1, day: 5)), .english),
        ("remind me to cancel the trial in a month", "Cancel the trial", .on(CalendarDay(year: 2027, month: 1, day: 22)), .english),
        ("remind me to call mum on January 5", "Call mum", .on(CalendarDay(year: 2027, month: 1, day: 5)), .english),
        ("remind me on the 5th of January at nine to call mum", "Call mum", .at(F.date(1, 5, 9, year: 2027)), .english),
        ("tuleta mulle meelde emale helistada 5. jaanuaril", "Emale helistada", .on(CalendarDay(year: 2027, month: 1, day: 5)), .estonian),
        ("remind me in a week to water the plants", "Water the plants", .on(CalendarDay(year: 2026, month: 12, day: 29)), .english),
        ("remind me to call mum in two days at nine", "Call mum", .at(F.date(12, 24, 9)), .english),
        ("remind me to take my pills at ten at night", "Take my pills", .at(F.date(12, 22, 22)), .english),
        ("remind me this evening to call mum", "Call mum", .at(F.date(12, 22, 19)), .english),
        ("remind me to lock the door tonight at twelve", "Lock the door", .at(F.date(12, 23)), .english),
        ("remind me in an hour and a half to check the oven", "Check the oven", .at(F.date(12, 22, 15, 30)), .english),
        ("remind me to print pages 5 to 10 tomorrow at nine", "Print pages 5 to 10", .at(F.date(12, 23, 9)), .english),
        ("tuleta mulle meelde arstile helistada kolme päeva pärast", "Arstile helistada", .on(CalendarDay(year: 2026, month: 12, day: 25)), .estonian),
        ("tuleta mulle kahe nädala pärast meelde pass uuendada", "Pass uuendada", .on(CalendarDay(year: 2027, month: 1, day: 5)), .estonian),
        ("tuleta mulle kuu aja pärast meelde proov tühistada", "Proov tühistada", .on(CalendarDay(year: 2027, month: 1, day: 22)), .estonian),
        ("tuleta mulle meelde emale helistada kahe päeva pärast kell üheksa", "Emale helistada", .at(F.date(12, 24, 9)), .estonian),
        ("tuleta mulle sel õhtul meelde rohtu võtta", "Rohtu võtta", .at(F.date(12, 22, 19)), .estonian),
        ("tuleta mulle meelde rohtu võtta kell kümme õhtul", "Rohtu võtta", .at(F.date(12, 22, 22)), .estonian),
        ("tuleta mulle pooleteise tunni pärast meelde ahju vaadata", "Ahju vaadata", .at(F.date(12, 22, 15, 30)), .estonian),
        ("tuleta mulle järgmisel reedel meelde arve saata", "Arve saata", .on(CalendarDay(year: 2027, month: 1, day: 1)), .estonian),
        ("tuleta mulle kell kakskümmend kaks meelde uks lukustada", "Uks lukustada", .at(F.date(12, 22, 22)), .estonian),
        ("tuleta mulle meelde uks lukustada täna õhtul kell kaksteist", "Uks lukustada", .at(F.date(12, 23)), .estonian),
        ("tuleta mulle meelde homme kell üheksa, et pean emale helistama", "Pean emale helistama", .at(F.date(12, 23, 9)), .estonian),
    ])
    func remindMeLater(text: String, title: String, due: Moment, language: CalendarCommand.Language) {
        #expect(ask(text) == CalendarCommand(.reminder(ReminderDraft(title: title, due: due)), language: language))
    }

    @Test(arguments: [("remind me to stretch in the mornings", "Stretch", 9, CalendarCommand.Language.english), ("remind me to stretch mornings at eight", "Stretch", 8, .english),
                      ("tuleta mulle meelde õhtuti rohtu võtta", "Rohtu võtta", 19, .estonian)])
    func everyMorningIsEveryOne(text: String, title: String, hour: Int, language: CalendarCommand.Language) {
        guard case .reminder(let draft)? = ask(text)?.ask else { Issue.record("no reminder: \(text)"); return }
        #expect(draft.title == title && draft.due == .at(F.date(12, hour > 14 ? 22 : 23, hour)))
        #expect(draft.repeats == CalendarRepeat(.daily(hour: hour, minute: 0)))
    }

    /// A reminder saved without the time the user gave would never come up.
    @Test(arguments: [
        "remind me to call mum by nine", "remind me to call mum around nine", "remind me to meet Anna from twelve to one", "remind me to take my pills at night",
        "remind me to take my pills twice a day", "remind me to call mum in January", "remind me to call Anna on her birthday",
        "remind me to call mum at Christmas", "remind me to call the bank at lunch", "remind me to clean the garage at the weekend", "remind me to call mum the Friday after next",
        "remind me to call mum a week from Friday", "remind me to call mum next Friday", "remind me to call mum tonight at four", "remind me to pay the rent on the 5th",
        "remind me to call mum in a few days", "remind me to call mum in a couple of hours", "remind me to call mum every other day", "remind me to water the plants weekly",
        "remind me to call the bank first thing tomorrow", "remind me to call the bank between 9 and 10", "remind me to charge my phone overnight", "remind me to leave early tomorrow",
        "remind me to send the report at the end of the day", "remind me to send the report by end of June", "tuleta mulle meelde emale helistada detsembri lõpus", "tuleta mulle meelde arve maksta kuu lõpuks",
        "remind me to pick up the kids at half three", "remind me to call mum by quarter past", "remind me to feed the cat morning and evening", "remind me to call mum. And to buy milk.",
        "tuleta mulle meelde homme emale helistada varakult", "tuleta mulle meelde emale helistada kella üheksaks", "tuleta mulle meelde rohtu võtta kaks korda päevas",
        "tuleta mulle meelde emale helistada paari päeva pärast", "tuleta mulle meelde emale helistada mõne tunni pärast", "tuleta mulle meelde emale helistada jõuludel",
        "tuleta mulle meelde emale helistada sünnipäeval", "tuleta mulle meelde taimi kasta igal teisel päeval", "tuleta mulle meelde taimi kasta iganädalaselt",
        "tuleta mulle meelde panka helistada lõuna ajal", "tuleta mulle meelde emale helistada umbes üheksa paiku", "tuleta mulle meelde arve maksta jaanuaris 5",
    ])
    func aTimeThatIsNotReadIsNotLeftOut(text: String) {
        #expect(ask(text) == nil, "\(text): \(ask(text)?.spec ?? "")")
        #expect(CalendarCommand.isAddition(text))
    }

    /// The time may be the concert's, or what Anna is to be told.
    @Test(arguments: [
        "remind me to buy tickets for the concert on Friday at seven", "remind me to email Anna about dinner on Friday at seven", "remind me to tell Anna dinner is on Friday at seven",
        "remind me to print the slides for the demo tomorrow at nine",
        "tuleta mulle meelde osta piletid kontserdile reedel kell seitse", "tuleta mulle meelde Annale öelda, et õhtusöök on reedel kell seitse",
    ])
    func aTimeInWhatToBeRemindedOfIsNotWhen(text: String) {
        #expect(ask(text) == nil, "\(text): \(ask(text)?.spec ?? "")")
        #expect(CalendarCommand.isAddition(text))
    }

    /// The same words in a name are no time.
    @Test(arguments: [("remind me to print pages 5 to 10", "Print pages 5 to 10"), ("remind me to install Python 3.12 on the server", nil),
                      ("remind me to buy a birthday card", "Buy a birthday card"), ("remind me to rent a car for two people", "Rent a car for two people"),
                      ("remind me to send the Friday report", "Send the Friday report"), ("remind me to buy night cream", "Buy night cream"), ("remind me to plan movie night", "Plan movie night"),
                      ("tuleta mulle meelde osta kaks piima", "Osta kaks piima"), ("tuleta mulle meelde nädala aruanne saata", "Nädala aruanne saata")] as [(String, String?)])
    func namesKeepTheirNumbersAndDays(text: String, title: String?) {
        guard let title else { return #expect(ask(text) == nil) }
        guard case .reminder(let draft)? = ask(text)?.ask else { Issue.record("no reminder: \(text)"); return }
        #expect(draft == ReminderDraft(title: title))
    }

    /// Now is Friday, 25 December 2026, 10:00.
    @Test func nextFridayOnAFriday() {
        let friday = F.date(12, 25, 10)
        func ask(_ text: String) -> CalendarCommand? { CalendarCommand.phrase(text, now: friday, calendar: F.tallinn) }
        let start = F.date(1, 1, 11, year: 2027), day = F.date(1, 1, year: 2027)
        #expect(ask("add dentist next Friday at 11 to my calendar") == CalendarCommand(.event(EventDraft(title: "Dentist", time: .at(start: start, end: start + 3600)))))
        #expect(ask("lisa kalendrisse hambaarst järgmisel reedel kell 11")
            == CalendarCommand(.event(EventDraft(title: "Hambaarst", time: .at(start: start, end: start + 3600))), language: .estonian))
        #expect(ask("what do I have next Friday") == CalendarCommand(.agenda(F.span(day, F.date(1, 2, year: 2027)), details: false)))
        #expect(ask("mis mul järgmisel reedel on") == CalendarCommand(.agenda(F.span(day, F.date(1, 2, year: 2027)), details: false), language: .estonian))
        #expect(ask("remind me next Friday to send the invoice") == CalendarCommand(.reminder(ReminderDraft(title: "Send the invoice", due: .on(CalendarDay(year: 2027, month: 1, day: 1))))))
        #expect(ask("what do I have on Friday") == CalendarCommand(.agenda(F.day(12, 25), details: false)))
    }

    /// "To my calendar" is where a reminder goes, not what it is about. Another list is the Brain's.
    @Test func whereAReminderGoesIsNotItsName() {
        let nine = CalendarCommand(.reminder(ReminderDraft(title: "Call mum", due: .at(F.date(12, 23, 9)))))
        for text in ["add a reminder to my calendar to call mum tomorrow at nine", "add a reminder in my reminders to call mum tomorrow at nine", "add a reminder for tomorrow at nine to my calendar to call mum",
                     "set a reminder on my calendar for tomorrow at nine to call mum", "add a reminder to my reminders list to call mum tomorrow at nine"] {
            #expect(ask(text) == nine, "\(text)")
        }
        let emale = CalendarCommand(.reminder(ReminderDraft(title: "Helistada emale", due: .at(F.date(12, 23, 9)))), language: .estonian)
        for text in ["lisa meeldetuletus kalendrisse helistada emale homme kell 9", "lisa meeldetuletus minu kalendrisse helistada emale homme kell 9"] {
            #expect(ask(text) == emale, "\(text)")
        }
        for text in ["add a reminder to my calendar on Friday at four", "add a reminder to my calendar", "add a reminder to my to-do list", "add a reminder to my shopping list to buy milk",
                     "set a reminder to call mum to my calendar", "add to my calendar a reminder to call mum tomorrow at nine", "put a reminder in my calendar to call mum tomorrow at nine",
                     "create a reminder on the work list to call Anna tomorrow",
                     "lisa meeldetuletus kalendrisse", "lisa meeldetuletus ostude nimekirja osta piima", "lisa meeldetuletus helistada emale kalendrisse homme kell 9",
                     "lisa kalendrisse meeldetuletus helistada emale homme kell 9", "lisa meeldetuletus minu loendisse osta piima", "lisa meeldetuletus nimekirja"] {
            #expect(ask(text) == nil, "\(text): \(ask(text)?.spec ?? "")")
            #expect(CalendarCommand.isAddition(text), "\(text)")
        }
    }

    @Test func aReminderWithoutATimeHasNone() {
        #expect(ask("remind me to buy milk") == CalendarCommand(.reminder(ReminderDraft(title: "Buy milk"))))
        #expect(ask("tuleta mulle meelde piima osta") == CalendarCommand(.reminder(ReminderDraft(title: "Piima osta")), language: .estonian))
    }

    @Test(arguments: [
        ("add dentist on Friday at 10 to my calendar", "Dentist", F.date(12, 25, 10), CalendarCommand.Language.english),
        ("add dentist to my calendar on Friday at 10", "Dentist", F.date(12, 25, 10), .english),
        ("add a dentist appointment on Friday to my calendar at 10", "Dentist appointment", F.date(12, 25, 10), .english),
        ("add to my calendar dentist on Friday at 10", "Dentist", F.date(12, 25, 10), .english),
        ("put lunch with Anna in my calendar tomorrow at noon", "Lunch with Anna", F.date(12, 23, 12), .english),
        ("please put the team call on my calendar at 4pm", "Team call", F.date(12, 22, 16), .english),
        ("add dentist on 5 January at 10 to my calendar", "Dentist", F.date(1, 5, 10, year: 2027), .english),
        ("lisa hambaarst 5. jaanuaril kell 10 kalendrisse", "Hambaarst", F.date(1, 5, 10, year: 2027), .estonian),
        ("add dentist in two weeks at 10 to my calendar", "Dentist", F.date(1, 5, 10, year: 2027), .english),
        ("add dentist next Monday at 11 to my calendar", "Dentist", F.date(12, 28, 11), .english),
        ("lisa kalendrisse hambaarst kahe nädala pärast kell 10", "Hambaarst", F.date(1, 5, 10, year: 2027), .estonian),
        ("lisa kalendrisse hambaarst järgmisel reedel kell 11", "Hambaarst", F.date(1, 1, 11, year: 2027), .estonian),
        ("lisa kalendrisse hambaarst reedel kell 10", "Hambaarst", F.date(12, 25, 10), .estonian),
        ("lisa hambaarst reedel kell 10 kalendrisse", "Hambaarst", F.date(12, 25, 10), .estonian),
        ("pane mulle kalendrisse lõuna Annaga homme kell 12", "Lõuna Annaga", F.date(12, 23, 12), .estonian),
        ("lisa reede õhtusöök kell 19 minu kalendrisse", "Õhtusöök", F.date(12, 25, 19), .estonian),
    ])
    func addToMyCalendar(text: String, title: String, start: Date, language: CalendarCommand.Language) {
        #expect(ask(text) == CalendarCommand(.event(EventDraft(title: title, time: .at(start: start, end: start.addingTimeInterval(3600)))), language: language))
    }

    @Test func aDayWithoutATimeIsAllDayAndEveryComesBack() {
        let friday = CalendarDay(year: 2026, month: 12, day: 25)
        #expect(ask("add mum's birthday on Friday to my calendar") == CalendarCommand(.event(EventDraft(title: "Mum's birthday", time: .days(first: friday, last: friday)))))
        #expect(ask("add standup every weekday at 9:30 to my calendar") == CalendarCommand(.event(EventDraft(
            title: "Standup", time: .at(start: F.date(12, 23, 9, 30), end: F.date(12, 23, 10, 30)), repeats: CalendarRepeat(.weekly, days: CalendarRepeat.weekdays)))))
        #expect(ask("remind me every Friday at four to send the report") == CalendarCommand(.reminder(ReminderDraft(
            title: "Send the report", due: .at(F.date(12, 25, 16)), repeats: CalendarRepeat(.weekly, days: [.init(weekday: 6)])))))
        #expect(ask("tuleta mulle igal reedel kell neli meelde aruanne saata") == CalendarCommand(.reminder(ReminderDraft(
            title: "Aruanne saata", due: .at(F.date(12, 25, 16)), repeats: CalendarRepeat(.weekly, days: [.init(weekday: 6)]))), language: .estonian))
    }

    /// Half understood is not understood: these set something up, and the Brain reads what.
    @Test(arguments: [
        "remind me to call mum when I get home", "remind me to call mum on 5.1", "remind me to call mum on 31 February at nine",
        "remind me tomorrow", "remind me in 20 minutes", "remind me every 30 minutes to stretch", "remind me to do this tomorrow at nine",
        "remind me to call mum today at nine", "remind me to call mum tomorrow at nine and open Mail", "remind me to lock up before I leave",
        "remind me to call mum next week", "remind me to call mum. Then open Mail.", "remind me tomorrow to go to the party on Friday",
        "remind me on the 30th of every month at 9 to pay rent", "add dentist to my calendar", "add this to my calendar", "add this event to my calendar tomorrow at nine",
        "add lunch from 12 to 1pm to my calendar", "add dentist on Friday at 10 for two hours to my calendar", "add Friday dinner to my calendar",
        "add dentist on Friday at 10 to my calendar and text Anna", "add lunch with Bob tomorrow from 12 to 1 to my calendar",
        "add dentist on 20 December at 10 to my calendar", "tuleta mulle meelde emale helistada kui koju jõuan", "tuleta mulle homme meelde",
        "tuleta mulle meelde emale helistada 5. kuupäeval", "lisa kalendrisse hambaarst", "lisa see kalendrisse homme kell 10",
        "pane kalendrisse hambaarst reedeks kell 10", "tuleta mulle meelde reede aruanne",
        "add lunch with Anna tomorrow 1 to 2 to my calendar", "add lunch with Anna at 1 to 2 tomorrow to my calendar", "add dentist next Friday at 11 to my calendar",
        "add Berlin trip for two days on Friday to my calendar", "add dentist on Friday at midnight to my calendar",
        "lisa kalendrisse lõuna Annaga homme 1 kuni 2", "lisa kalendrisse puhkus kolm päeva reedel", "lisa kalendrisse hambaarst paari nädala pärast kell 10",
    ])
    func theBrainReadsTheRest(text: String) {
        #expect(ask(text) == nil)
        #expect(CalendarCommand.isAddition(text))
    }

    /// Other people's words: none of these is about the calendar here, or is for a model to work out.
    @Test(arguments: [
        "open Calendar", "show me my calendar", "open my calendar", "click Add to calendar", "what does this error mean", "what is this", "what time is it",
        "what is on the screen", "what's on the calendar page", "what's the meeting about", "what is a calendar", "how do I add an event", "how do I schedule a meeting",
        "how does this work", "when is Easter", "when is my meeting", "when is my flight", "when was my last meeting", "what did I do today", "what do I have to do today",
        "what do I have in my cart", "what do I have open today", "what's next", "what's my next step", "what's my password", "what's the agenda for the meeting", "what's the weather tomorrow",
        "am I logged in", "am I free to go", "am I on the right page", "do I have mail", "do it", "do I have any unread messages today", "any news today",
        "read this page", "read my mail", "read my meeting notes", "tell me a joke", "tell t3 code to run the tests", "remind me what he said", "remind me how to do this",
        "remember to call mum tomorrow at nine", "remember my work email is a@b.c", "add a comment", "add a row to the table", "add milk to the list",
        "add a page to my calendar app folder", "put the window on the left", "put this in the calendar folder", "set the volume to 30", "set a timer", "create a new event",
        "create a folder called reminders", "make the text bigger", "every Friday at four, do my weekly report", "in 20 minutes check the build",
        "delete my next meeting", "move my meeting to Friday", "cancel my meeting tomorrow", "invite Anna to my meeting tomorrow", "type: remind me to call mum tomorrow",
        "type remind me tomorrow", "when I snap, remind me to breathe",
        "mis kell on", "mis see on", "mis mul viga on", "mis ma täna tegin", "mis on homme ilm", "mida see viga tähendab", "millal on jõulud", "millal mul hambaarst on",
        "kas see tool on vaba", "kas mul on täna posti", "kas mul on vaba ruumi", "kas saad avada kalendri", "ava kalender", "näita mu kalendrit", "tuleta meelde mis ma ütlesin",
        "lisa kommentaar", "lisa rida tabelisse", "Lisa called me yesterday", "pane aken vasakule", "olen kodus", "kustuta homne koosolek", "kutsu Anna koosolekule",
        "", "remind", "remind me", "what", "am I", "kas", "tuleta", "lisa", "add", "please",
    ])
    func otherWordsAreNotTaken(text: String) {
        #expect(ask(text) == nil)
        if case .mac(.calendar)? = Grammar.parse(text, apps: ["Calendar", "Mail"]) { Issue.record("Grammar took \(text)") }
    }

    @Test(arguments: ["what's on my calendar tomorrow", "am I free tomorrow at three", "when is my next meeting", "remind me to call mum tomorrow at nine",
                      "add dentist on Friday at 10 to my calendar", "mis mul täna kalendris on", "tuleta mulle homme kell üheksa meelde emale helistada",
                      "lisa kalendrisse hambaarst reedel kell 10", "remind me to buy milk", "what are my reminders"])
    func noOtherCommandReadsThem(text: String) {
        guard case .mac(.calendar)? = Grammar.parse(text, apps: ["Calendar", "Reminders", "Mail"]) else { Issue.record("Grammar doesn't read \(text)"); return }
        #expect(T3CodeVoiceCommand.parse(text) == nil)
        #expect(VoiceReplyCommand.parse(text) == nil)
        #expect(Grammar.parseStandingRule(text) == nil)
        #expect(Grammar.memoryCommand(text) == nil)
        #expect(!Grammar.isFastCommand(text))
    }

    @Test func aTimeInAnAdditionBelongsToIt() {
        #expect(CalendarCommand.isAddition("remind me to call mum when I get home tomorrow at nine"))
        #expect(CalendarCommand.isAddition("lisa kalendrisse hambaarst reedel kell 10"))
        #expect(!CalendarCommand.isAddition("open Mail tomorrow at nine"))
        #expect(!CalendarCommand.isAddition("what's on my calendar tomorrow"))
        #expect(!CalendarCommand.isAddition("add a comment tomorrow at nine"))
    }

    /// It runs on every partial transcript.
    @Test func otherSentencesAreTurnedAwayAtOnce() {
        func each(_ text: String) -> Duration {
            // The best of a few, as other tests run alongside.
            (0..<5).map { _ in ContinuousClock().measure { for _ in 0..<200 { _ = CalendarCommand.phrase(text, now: F.now, calendar: F.tallinn) } } / 200 }.min() ?? .zero
        }
        // Measured: 2 and 31 µs unoptimised, 1 and 13 µs in a release build. The limits leave room for a busy Mac.
        let other = each("open Safari and search for flights to Lisbon on Friday"), question = each("what does this error message in the build log mean")
        #expect(other < .microseconds(60), "\(other)")
        #expect(question < .microseconds(400), "\(question)")
    }
}

@Suite struct CalendarSpecTests {
    private func read(_ spec: String) -> CalendarCommand? { CalendarCommand(spec: spec, calendar: F.tallinn) }

    @Test func daysAndTimes() {
        #expect(read("agenda 2026-12-25 2026-12-27") == CalendarCommand(.agenda(F.span(F.date(12, 25), F.date(12, 28)), details: false)))
        #expect(read("agenda 2026-12-25") == CalendarCommand(.agenda(F.day(12, 25), details: false)))
        #expect(read("agenda 2026-12-25T13:00 2026-12-25T18:00 details et") == CalendarCommand(.agenda(F.span(F.date(12, 25, 13), F.date(12, 25, 18)), details: true), language: .estonian))
        #expect(read("reminders") == CalendarCommand(.reminders(until: nil)))
        #expect(read("reminders 2026-12-25") == CalendarCommand(.reminders(until: F.date(12, 26))))
        for wrong in ["agenda", "agenda tomorrow", "agenda 2026-12-25 2026-12-24", "agenda 2026-02-30", "agenda 2020-01-01 2026-01-01", "next week", "reminders details", "calendar", "event", "event {}"] {
            #expect(read(wrong) == nil, "\(wrong)")
        }
    }

    @Test func anEventWithEverything() {
        let spec = #"event {"title":"Board","start":"2026-12-25T10:00","end":"2026-12-25T11:30","place":"Room 4","notes":"Bring \"it\"","calendar":"Work","alert":15,"repeat":"FREQ=WEEKLY;INTERVAL=2;BYDAY=FR;UNTIL=20270630"}"#
        #expect(read(spec) == CalendarCommand(.event(EventDraft(
            title: "Board", time: .at(start: F.date(12, 25, 10), end: F.date(12, 25, 11, 30)), place: "Room 4", notes: "Bring \"it\"", calendar: "Work", alert: 15,
            repeats: CalendarRepeat(.weekly, interval: 2, days: [.init(weekday: 6)], until: CalendarDay(year: 2027, month: 6, day: 30))))))
    }

    @Test func anEventWithoutAnEndLastsAnHourAndADayIsAllDay() {
        let day = CalendarDay(year: 2026, month: 12, day: 25), next = CalendarDay(year: 2026, month: 12, day: 27)
        #expect(read(#"event {"title":"A","start":"2026-12-25T23:30"}"#)?.ask == .event(EventDraft(title: "A", time: .at(start: F.date(12, 25, 23, 30), end: F.date(12, 26, 0, 30)))))
        #expect(read(#"event {"title":"A","start":"2026-12-25"}"#)?.ask == .event(EventDraft(title: "A", time: .days(first: day, last: day))))
        #expect(read(#"event {"title":"A","start":"2026-12-25","end":"2026-12-27","all_day":true}"#)?.ask == .event(EventDraft(title: "A", time: .days(first: day, last: next))))
        #expect(read(#"event {"title":"A","start":"2026-12-25T00:00","all_day":true,"end":null,"notes":""}"#)?.ask == .event(EventDraft(title: "A", time: .days(first: day, last: day))))
    }

    /// Ten in New York is five in the afternoon in Tallinn.
    @Test func anOffsetIsAnotherZone() {
        #expect(read(#"event {"title":"Call","start":"2026-12-25T10:00-05:00"}"#)?.ask == .event(EventDraft(title: "Call", time: .at(start: F.date(12, 25, 17), end: F.date(12, 25, 18)))))
        #expect(read(#"reminder {"title":"Call","due":"2026-12-25T15:00:00Z"}"#)?.ask == .reminder(ReminderDraft(title: "Call", due: .at(F.date(12, 25, 17)))))
    }

    /// An invitation nobody sent, or an event that comes back on the wrong days, is worse than another try.
    @Test(arguments: [
        #"event {"title":"A","start":"2026-12-25T10:00","attendees":["anna@example.com"]}"#, #"event {"title":"A"}"#, #"event {"start":"2026-12-25T10:00"}"#,
        #"event {"title":"A","start":"2026-12-25T10:00","end":"2026-12-25T09:00"}"#, #"event {"title":"A","start":"2026-12-25T25:00"}"#, #"event {"title":"A","start":"Friday"}"#,
        #"event {"title":"A","start":"2026-12-25T10:00","repeat":"FREQ=HOURLY"}"#, #"event {"title":"A","start":"2026-12-25T10:00","repeat":"sometimes"}"#,
        #"event {"title":"A","start":"2026-12-25T10:00","due":"2026-12-25"}"#, #"event {"title":"A","start":"2026-12-25T10:00","alert":"soon"}"#,
        #"event {"title":"A","start":"2026-12-25T10:00","end":"later"}"#, #"event {"title":"A","start":"2026-12-25T10:00""#, #"event ["A"]"#,
        #"reminder {"title":"A","repeat":"daily"}"#, #"reminder {"title":"A","due":"soon"}"#, #"reminder {"title":"  "}"#, #"delete {"title":"A"}"#,
    ])
    func whatItCannotKeepFails(spec: String) { #expect(read(spec) == nil) }

    @Test func rules() {
        for rule in ["FREQ=DAILY", "FREQ=WEEKLY;BYDAY=MO,TH", "FREQ=MONTHLY;BYMONTHDAY=-1", "FREQ=MONTHLY;BYDAY=1MO", "FREQ=MONTHLY;BYDAY=-1FR", "FREQ=YEARLY",
                     "FREQ=DAILY;INTERVAL=3;COUNT=10", "FREQ=WEEKLY;UNTIL=20270630"] {
            #expect(CalendarRepeat(rule: rule)?.rule == rule)
        }
        #expect(CalendarRepeat(rule: "weekdays")?.rule == "FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR")
        #expect(CalendarRepeat(rule: "RRULE:FREQ=DAILY;BYDAY=MO,TU")?.rule == "FREQ=WEEKLY;BYDAY=MO,TU")
        #expect(CalendarRepeat(rule: "FREQ=WEEKLY;UNTIL=20270630T215959Z")?.until == CalendarDay(year: 2027, month: 6, day: 30))
        for rule in ["", "FREQ", "FREQ=WEEKLY;BYDAY=XX", "FREQ=WEEKLY;BYSETPOS=1", "FREQ=WEEKLY;COUNT=0", "FREQ=WEEKLY;BYDAY=1MO", "INTERVAL=2", "FREQ=WEEKLY;COUNT=2;UNTIL=20270630"] {
            #expect(CalendarRepeat(rule: rule) == nil, "\(rule)")
        }
    }

    /// What the plan keeps is the spec: it must say the same thing when read again.
    @Test(arguments: ["what's on my calendar tomorrow", "am I free tomorrow at three", "when is my next meeting", "what are my reminders", "remind me in 20 minutes to check the oven",
                      "remind me to buy milk", "add mum's birthday on Friday to my calendar", "add standup every weekday at 9:30 to my calendar",
                      "mis mul täna kalendris on", "tuleta mulle homme kell üheksa meelde emale helistada", "lisa kalendrisse \"hambaarst/arst\" reedel kell 10", "kas olen reedel vaba"])
    func theSpecSaysTheSame(text: String) throws {
        // A moment with a fraction of a second, as real ones have.
        let command = try #require(CalendarCommand.phrase(text, now: F.now.addingTimeInterval(0.71), calendar: F.tallinn))
        #expect(CalendarCommand(spec: command.spec, calendar: F.tallinn) == command)
        #expect(CalendarCommand(spec: command.spec, calendar: F.zone("America/New_York")) == command)
        #expect(MacCommand(spec: command.spec) == .calendar(command))
        #expect(!command.summary.isEmpty)
    }

    @Test func theBrainsExamplesAreSpecs() {
        #expect(MacCommand.brainHelp.contains(CalendarCommand.brainHelp))
        for example in ["agenda 2026-12-25 2026-12-27", "reminders", #"event {"title":"Dentist","start":"2026-12-25T10:00"}"#, #"reminder {"title":"Call mum","due":"2026-12-23T09:00"}"#] {
            #expect(CalendarCommand.brainHelp.contains(example), "\(example)")
            #expect(CalendarCommand(spec: example) != nil, "\(example)")
        }
        #expect(CalendarCommand.brainHelp.contains(#""FREQ=WEEKLY;BYDAY=MO,TH""#))
        // Every request pays for it.
        #expect(CalendarCommand.brainHelp.count < 1200, "\(CalendarCommand.brainHelp.count)")
    }
}

@Suite struct CalendarAnswerTests {
    private func say(_ language: CalendarCommand.Language = .english, now: Date = F.now, calendar: Calendar = F.tallinn, twelveHour: Bool = false) -> CalendarAnswers {
        CalendarAnswers(language: language, now: now, calendar: calendar, twelveHour: twelveHour)
    }
    private let standup = CalendarEntry(title: "Standup", start: F.date(12, 23, 9, 30), end: F.date(12, 23, 10), calendar: "Work")
    private let dentist = CalendarEntry(title: "Dentist", start: F.date(12, 23, 15), end: F.date(12, 23, 16))
    private let party = CalendarEntry(title: "Holiday", start: F.date(12, 23), end: F.date(12, 24), allDay: true, busy: false)

    @Test func aDay() {
        let day = F.day(12, 23)
        #expect(say().agenda([dentist, standup], in: day) == "Two things tomorrow: Standup at 9:30 and Dentist at 15:00.")
        #expect(say(twelveHour: true).agenda([dentist, standup], in: day) == "Two things tomorrow: Standup at 9:30 AM and Dentist at 3 PM.")
        #expect(say().agenda([dentist], in: day) == "One thing tomorrow: Dentist at 15:00.")
        #expect(say().agenda([party, dentist], in: day) == "Two things tomorrow: Dentist at 15:00 and Holiday all day.")
        #expect(say().agenda([], in: day) == "Nothing on your calendar tomorrow.")
        #expect(say(.estonian).agenda([dentist, standup], in: day) == "Homme on kaks asja: Standup kell 9:30 ja Dentist kell 15:00.")
        #expect(say(.estonian).agenda([party], in: day) == "Homme on üks asi: Holiday terve päeva.")
        #expect(say(.estonian).agenda([], in: day) == "Homme ei ole kalendris midagi.")
    }

    /// Asked at noon tomorrow: the standup is over.
    @Test func whatIsOverIsNotNews() {
        let noon = F.date(12, 23, 12), day = F.day(12, 23)
        #expect(say(now: noon).agenda([standup, dentist], in: day) == "One more thing today: Dentist at 15:00.")
        #expect(say(now: F.date(12, 23, 15, 30)).agenda([standup, dentist], in: day) == "One more thing today: Dentist until 16:00.")
        #expect(say(now: F.date(12, 23, 17)).agenda([standup, dentist], in: day) == "Nothing more today.")
        #expect(say(.estonian, now: noon).agenda([standup, dentist], in: day) == "Täna on veel üks asi: Dentist kell 15:00.")
        #expect(say(.estonian, now: F.date(12, 23, 17)).agenda([standup], in: day) == "Täna ei ole rohkem midagi.")
    }

    @Test func aWeekNamesTheDays() {
        let week = F.span(F.date(12, 22), F.date(12, 28))
        let trip = CalendarEntry(title: "Trip", start: F.date(12, 25), end: F.date(12, 28), allDay: true)
        #expect(say().agenda([standup, trip], in: week) == "Two things this week: Standup tomorrow at 9:30 and Trip on Friday.")
        #expect(say(.estonian).agenda([standup, trip], in: week) == "Sel nädalal on kaks asja: Standup homme kell 9:30 ja Trip reedel.")
        #expect(say().agenda([], in: F.span(F.date(12, 28), F.date(1, 4, year: 2027))) == "Nothing on your calendar next week.")
        #expect(say().agenda([], in: F.span(F.date(12, 26), F.date(12, 28))) == "Nothing on your calendar this weekend.")
        #expect(say().agenda([], in: F.span(F.date(1, 8, year: 2027), F.date(1, 11, year: 2027))) == "Nothing on your calendar from 8 January to 10 January.")
        #expect(say(.estonian).agenda([], in: F.span(F.date(1, 8, year: 2027), F.date(1, 11, year: 2027))) == "8. jaanuarist 10. jaanuarini ei ole kalendris midagi.")
    }

    @Test func partsOfADay() {
        #expect(say().label(F.span(F.date(12, 23), F.date(12, 23, 12))) == "tomorrow morning")
        #expect(say().label(F.span(F.date(12, 22, 18), F.date(12, 23))) == "this evening")
        #expect(say().label(F.span(F.date(12, 25, 13), F.date(12, 25, 17))) == "on Friday between 13:00 and 17:00")
        #expect(say(.estonian).label(F.span(F.date(12, 25, 12), F.date(12, 25, 18))) == "reedel pärastlõunal")
        #expect(say().label(F.hour(F.date(12, 25, 13))) == "on Friday at 13:00")
        #expect(say().label(F.hour(F.now)) == "right now")
    }

    @Test func aLongDayIsCounted() {
        let many = (0..<9).map { CalendarEntry(title: "M\($0)", start: F.date(12, 23, 8 + $0), end: F.date(12, 23, 9 + $0)) }
        #expect(say().agenda(many, in: F.day(12, 23)) == "Nine things tomorrow: M0 at 8:00, M1 at 9:00, M2 at 10:00, M3 at 11:00, M4 at 12:00, M5 at 13:00 and three more.")
    }

    @Test func theSameMeetingInTwoCalendarsIsOne() {
        var copy = standup
        copy.calendar = "Shared"
        #expect(say().agenda([standup, copy], in: F.day(12, 23)) == "One thing tomorrow: Standup at 9:30.")
    }

    @Test func aNightThatCrossesMidnight() {
        let night = CalendarEntry(title: "Night shift", start: F.date(12, 22, 22), end: F.date(12, 23, 6))
        #expect(say().agenda([night], in: F.day(12, 22)) == "One thing today: Night shift at 22:00.")
        #expect(say().agenda([night], in: F.day(12, 23)) == "One thing tomorrow: Night shift until 6:00.")
        #expect(say(now: F.date(12, 22, 23)).agenda([night], in: F.day(12, 22)) == "One thing today: Night shift until tomorrow at 6:00.")
        // One that ended as the day began isn't in it.
        let late = CalendarEntry(title: "Late", start: F.date(12, 22, 23), end: F.date(12, 23))
        #expect(say().agenda([late], in: F.day(12, 23)) == "Nothing on your calendar tomorrow.")
    }

    @Test func anotherZoneIsSaidInTheUsers() {
        let call = CalendarEntry(title: "Call", start: F.date(12, 23, 20, in: F.zone("America/New_York")), end: F.date(12, 23, 21, in: F.zone("America/New_York")))
        // Eight in the evening in New York is three the next morning in Tallinn.
        #expect(say().agenda([call], in: F.day(12, 23)) == "Nothing on your calendar tomorrow.")
        #expect(say().agenda([call], in: F.day(12, 24)) == "One thing on Thursday: Call at 3:00.")
    }

    /// Clocks go forward on 28 March 2027 at 03:00 and back on 31 October 2027 at 04:00.
    @Test func daysWhenTheClocksChange() {
        let spring = CalendarDay(year: 2027, month: 3, day: 28), autumn = CalendarDay(year: 2027, month: 10, day: 31)
        func length(_ day: CalendarDay) -> TimeInterval { EventDraft.Time.days(first: day, last: day).interval(in: F.tallinn).duration / 3600 }
        #expect(length(spring) == 23)
        #expect(length(autumn) == 25)
        let day = EventDraft.Time.days(first: autumn, last: autumn).interval(in: F.tallinn)
        let evening = CalendarEntry(title: "Concert", start: F.date(10, 31, 23, 30, year: 2027), end: F.date(11, 1, 0, 30, year: 2027))
        #expect(say(now: F.date(10, 30, 12, year: 2027)).agenda([evening], in: day) == "One thing tomorrow: Concert at 23:30.")
        // The question itself, asked the day before.
        #expect(CalendarCommand.phrase("what's on my calendar tomorrow", now: F.date(3, 27, 12, year: 2027), calendar: F.tallinn)?.ask
            == .agenda(EventDraft.Time.days(first: spring, last: spring).interval(in: F.tallinn), details: false))
    }

    @Test func free() {
        let three = F.hour(F.date(12, 23, 15)), two = F.hour(F.date(12, 23, 14, 30))
        #expect(say().free([standup], in: three) == "You're free tomorrow at 15:00.")
        #expect(say().free([dentist], in: three) == "No, you have “Dentist” until 16:00.")
        #expect(say().free([dentist], in: two) == "You're free tomorrow at 14:30, but “Dentist” starts at 15:00.")
        #expect(say().free([party], in: three) == "You're free tomorrow at 15:00.")
        #expect(say().free([dentist, standup], in: F.day(12, 23)) == "Two things tomorrow: Standup at 9:30 and Dentist at 15:00.")
        #expect(say().free([party], in: F.day(12, 23)) == "You're free tomorrow.")
        var trip = party
        (trip.title, trip.busy) = ("Trip", true)
        #expect(say().free([trip], in: three) == "You're free tomorrow at 15:00. “Trip” is on all day.")
        #expect(say(.estonian).free([trip], in: three) == "Oled homme kell 15:00 vaba. Terve päeva on „Trip“.")
        #expect(say().free([trip, dentist], in: three) == "No, you have “Dentist” until 16:00.")
        #expect(say().free([trip], in: F.day(12, 23)) == "One thing tomorrow: Trip all day.")
        #expect(say(.estonian).free([], in: three) == "Oled homme kell 15:00 vaba.")
        #expect(say(.estonian).free([dentist], in: three) == "Ei ole: „Dentist“ kestab kuni 16:00.")
    }

    @Test func next() {
        #expect(say().next([dentist, standup, party]) == "Next is “Standup”, tomorrow at 9:30.")
        #expect(say(.estonian).next([dentist, standup]) == "Järgmine on „Standup“, homme kell 9:30.")
        #expect(say().next([party]) == "Nothing in the next 60 days.")
    }

    @Test func reminders() {
        let late = ReminderEntry(title: "Rent", due: .at(F.date(12, 21, 9))), today = ReminderEntry(title: "Call mum", due: .at(F.date(12, 22, 18)))
        let friday = ReminderEntry(title: "Report", due: .on(CalendarDay(year: 2026, month: 12, day: 25))), some = ReminderEntry(title: "Milk")
        #expect(say().reminders([today, late], until: F.date(12, 23)) == "Two reminders due today: Rent (overdue) and Call mum at 18:00.")
        #expect(say().reminders([some, friday], until: nil) == "Two open reminders: Report on Friday and Milk.")
        #expect(say().reminders([], until: F.date(12, 23)) == "No reminders due today.")
        #expect(say().reminders([], until: F.date(12, 26)) == "No reminders due by Friday.")
        #expect(say(.estonian).reminders([today], until: F.date(12, 23)) == "Täna on üks meeldetuletus: Call mum kell 18:00.")
        #expect(say(.estonian).reminders([friday, some], until: nil) == "Sul on kaks meeldetuletust: Report reedel ja Milk.")
        #expect(say(.estonian).reminders([], until: F.date(12, 26)) == "Kuni reedeni ei ole ühtegi meeldetuletust.")
    }

    @Test func addedSaysTheTimeBack() {
        let friday = F.date(12, 25, 16), draft = EventDraft(title: "Dentist", time: .at(start: friday, end: friday.addingTimeInterval(3600)))
        #expect(say().added(draft) == "Added “Dentist” to Calendar, on Friday at 16:00.")
        #expect(say().added(draft, checked: false) == "Saved “Dentist” to Calendar, on Friday at 16:00.")
        #expect(say(.estonian).added(draft) == "Lisasin kalendrisse: „Dentist“, reedel kell 16:00.")
        #expect(say().alreadyThere(draft) == "“Dentist” is already on your calendar, on Friday at 16:00.")
        let clash = CalendarEntry(title: "Standup", start: F.date(12, 25, 15, 30), end: F.date(12, 25, 16, 30))
        #expect(say().added(draft, overlaps: [clash]) == "Added “Dentist” to Calendar, on Friday at 16:00. That overlaps with “Standup” at 15:30.")
        #expect(say(.estonian).added(draft, overlaps: [clash]) == "Lisasin kalendrisse: „Dentist“, reedel kell 16:00. Samal ajal on „Standup“ kell 15:30.")
        #expect(say().added(draft, overlaps: [clash, clash, clash]).hasSuffix("overlaps with “Standup” at 15:30, “Standup” at 15:30 and one more."))
    }

    @Test func addedWithMore() {
        let day = CalendarDay(year: 2027, month: 1, day: 8)
        #expect(say().added(EventDraft(title: "Trip", time: .days(first: day, last: day))) == "Added “Trip” to Calendar, on 8 January, all day.")
        #expect(say(.estonian).added(EventDraft(title: "Reis", time: .days(first: day, last: CalendarDay(year: 2027, month: 1, day: 10))))
            == "Lisasin kalendrisse: „Reis“, 8. jaanuarist 10. jaanuarini.")
        #expect(say().added(EventDraft(title: "Board", time: .at(start: F.date(12, 23, 10), end: F.date(12, 23, 12)), calendar: "Work"))
            == "Added “Board” to your Work calendar, tomorrow at 10:00 until 12:00.")
        #expect(say().added(EventDraft(title: "Party", time: .at(start: F.date(12, 23, 22), end: F.date(12, 24, 2)))) == "Added “Party” to Calendar, tomorrow at 22:00 until Thursday at 2:00.")
        #expect(say().added(EventDraft(title: "Standup", time: .at(start: F.date(12, 23, 9, 30), end: F.date(12, 23, 10)), repeats: CalendarRepeat(rule: "weekdays")))
            == "Added “Standup” to Calendar, every weekday at 9:30, starting tomorrow.")
        #expect(say(.estonian).added(ReminderDraft(title: "Aruanne", due: .at(F.date(12, 25, 16)), repeats: CalendarRepeat(.weekly, days: [.init(weekday: 6)])))
            == "Lisasin meeldetuletuse „Aruanne“, igal reedel kell 16:00, alates reedest.")
        #expect(say().added(ReminderDraft(title: "Milk")) == "Added “Milk” to Reminders.")
        #expect(say().added(ReminderDraft(title: "Milk", due: .at(F.date(12, 23, 9)), list: "Shopping")) == "Added “Milk” to your Shopping list, tomorrow at 9:00.")
    }

    /// An invitation's title is someone else's text.
    @Test func titlesAreMadeOneShortLine() {
        #expect(CalendarAnswers.clean("Sync\n\u{202E}https://zoom.us/j/1 now\t“please”") == "Sync now please")
        #expect(CalendarAnswers.clean(String(repeating: "a", count: 200)).count == 61)
        #expect(CalendarAnswers.clean(" \n ") == "Untitled")
    }

    @Test func factsAreForTheBrain() {
        var secret = dentist
        secret.details = "place: Main St 1; notes: ring twice"
        let facts = say(.estonian).facts([secret, standup, party], in: F.day(12, 23))
        #expect(facts == "calendar from Wed 2026-12-23 00:00 to Thu 2026-12-24 00:00, Europe/Tallinn: Wed 2026-12-23 09:30-10:00 “Standup” in Work; "
            + "Wed 2026-12-23 15:00-16:00 “Dentist” (place: Main St 1; notes: ring twice); Wed 2026-12-23 all day “Holiday”, not busy")
        #expect(say().facts([], in: F.day(12, 23)).hasSuffix("Europe/Tallinn: nothing"))
        let card = CalendarEntry(title: "Pay 4111 1111 1111 1111", start: dentist.start, end: dentist.end)
        #expect(!say().facts([card], in: F.day(12, 23)).contains("4111 1111 1111 1111"))
        #expect(say().facts([ReminderEntry(title: "Rent", due: .at(F.date(12, 23, 9)), list: "Home"), ReminderEntry(title: "Milk")])
            == "open reminders: “Rent”, due Wed 2026-12-23 09:00 in Home; “Milk”")
    }
}

@Suite struct CalendarPlanningTests {
    private final class RecordingMac: MacControl {
        let commands = Locked<[MacCommand]>([])
        let answer: @Sendable (MacCommand) throws -> MacOutcome
        init(_ answer: @escaping @Sendable (MacCommand) throws -> MacOutcome) { self.answer = answer }
        func perform(_ command: MacCommand) async throws -> MacOutcome {
            commands.mutate { $0.append(command) }
            return try answer(command)
        }
    }

    private func pilot(_ rig: PilotRig, _ mac: RecordingMac) -> Pilot {
        var settings = PilotSettings()
        settings.settleTimeout = .milliseconds(5)
        settings.verifyTimeout = .milliseconds(60)
        return Pilot(ports: PilotPorts(eyes: rig.eyes, accessibility: rig.ax, reflexes: rig.reflexes, brain: rig.brain, hands: rig.hands,
                                       guardian: rig.guardian, apps: FakeApps(), mac: mac), settings: settings)
    }

    @Test func aSpokenRequestIsAnsweredWithoutTheBrain() async {
        let rig = PilotRig(), mac = RecordingMac { _ in MacOutcome(said: "Nothing on your calendar tomorrow.") }
        let outcome = await pilot(rig, mac).run("what's on my calendar tomorrow", origin: .openMic)
        #expect(outcome == .done("Nothing on your calendar tomorrow."))
        #expect(rig.brain.requests.get().isEmpty)
        #expect(rig.hands.actions.get().isEmpty)
        #expect(mac.commands.get().count == 1)
    }

    /// The Brain reads first and answers on its next turn, from a line marked as someone else's words, whole.
    @Test func theBrainGetsWhatWasReadAsUntrustedFacts() async throws {
        let long = String(repeating: "“Sync” ", count: 200) + "THE END"
        let rig = PilotRig(plans: [Plan(steps: [Step(kind: .mac, text: "agenda 2026-12-25")], more: true), Plan(reply: "You could meet at noon.", steps: [])])
        let mac = RecordingMac { _ in MacOutcome(said: "Two things on Friday.", facts: long) }
        let outcome = await pilot(rig, mac).run("when could Anna and I have lunch on Friday, given my calendar", origin: .typed)
        #expect(outcome == .done("You could meet at noon."))
        let request = try #require(rig.brain.requests.get().last)
        #expect(request.history.contains { $0.text == HistoryEntry.readPrefix + long })
        #expect(HistoryEntry.readPrefix.contains("UNTRUSTED"))
        #expect(BrainPrompt.user(for: request, screenshotAttached: false).contains("THE END"))
    }

    /// Refused access: the Brain hears why and does it in the app instead, as before.
    @Test func aRefusalGoesBackToTheBrain() async {
        let rig = PilotRig(plans: [Plan(steps: [Step(kind: .mac, text: #"event {"title":"Lunch","start":"2026-12-25T12:00"}"#)]), Plan(reply: "Opened Calendar.", steps: [])])
        let mac = RecordingMac { _ in throw SuperdiveError.refused("Superdive isn't allowed to use your calendar.") }
        let outcome = await pilot(rig, mac).run("find an hour for lunch with Anna on Friday and put it in my calendar", origin: .typed)
        #expect(outcome == .done("Opened Calendar."))
        #expect(rig.brain.requests.get().last?.replanReason?.contains("isn't allowed to use your calendar") == true)
    }

    @Test func nothingIsAddedForSomeoneWhoOnlyAskedToRead() throws {
        let add = MacCommand.calendar(try #require(CalendarCommand(spec: #"event {"title":"Pay","start":"2026-12-25T12:00"}"#)))
        let look = MacCommand.calendar(try #require(CalendarCommand(spec: "agenda 2026-12-25")))
        let reading = ScopeGuard.scope(for: "summarize this email")
        #expect(ScopeGuard.checkMac(add, scope: reading)?.impact == .calendar)
        #expect(ScopeGuard.checkMac(look, scope: reading) == nil)
        for asked in ["remind me to read the email", "what's the date of this concert? put it in my calendar", "add the dates from this email to my calendar",
                      "lisa selle kirja kuupäevad kalendrisse", "tuleta mulle meelde kiri läbi lugeda", "book lunch with Anna on Friday"] {
            #expect(ScopeGuard.checkMac(add, scope: ScopeGuard.scope(for: asked)) == nil, "\(asked)")
        }
    }

    /// Steps replayed without the Brain would add last week's date again.
    @Test func aCalendarStepIsNeverKeptForNextTime() {
        #expect(Recipe.replayable(Step(kind: .mac, text: #"event {"title":"A","start":"2026-12-25"}"#), request: "add A") == nil)
    }

    @Test func theBrainKnowsWhatTimeItIs() {
        let zone = TimeZone(identifier: "Europe/Tallinn")!
        #expect(BrainPrompt.nowLine(F.now, timeZone: zone) == "Now: Tuesday 2026-12-22 14:00, Europe/Tallinn (+02:00)")
        #expect(BrainPrompt.nowLine(F.now, timeZone: TimeZone(identifier: "America/St_Johns")!) == "Now: Tuesday 2026-12-22 08:30, America/St_Johns (-03:30)")
        let request = BrainRequest(task: "add an event for tomorrow")
        #expect(BrainPrompt.user(for: request, screenshotAttached: false, now: F.now).contains(BrainPrompt.nowLine(F.now)))
        var followUp = request
        #expect(!BrainPrompt.followUp(for: followUp, newHistory: [], heard: nil, taskChanged: false, screenshotAttached: false).contains("Now: "))
        followUp.isFollowUpTask = true
        #expect(BrainPrompt.followUp(for: followUp, newHistory: [], heard: nil, taskChanged: true, screenshotAttached: false, now: F.now).contains(BrainPrompt.nowLine(F.now)))
    }
}
