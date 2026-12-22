import Foundation
import Testing
@testable import SuperdiveCore

/// What people say about time, and what must come of it: a corpus instead of examples, as a rule that is right for one
/// sentence takes another away. Now is Tuesday, 22 December 2026, 10:00:20 in Tallinn.
///
/// Each line is a sentence, "=>", and what reads it:
/// - `at 23.12 09:00 | open Mail`, `in 20 min | …`, `daily 09:00 | …`, `mon thu 16:00 | …`, `weekdays 09:00 | …`,
///   `monthly 5 09:00 | …`, `each 30 min | …`: a schedule with this time and this request
/// - `watch the build is done | open the log`: a watch and what follows it (`remind: …` when it is only told)
/// - `reminder 23.12 09:00 | Call mum` (`-` without a time), `event 25.12 10:00 | Dentist`
/// - `brain`, or the name of the family that reads it
@Suite struct LaterCorpusTests {
    static let calendar = CalendarFixture.tallinn
    static let now = LaterFixture.date(12, 22, 10, 0, 20)

    struct Line: Sendable, CustomTestStringConvertible {
        var text: String
        var expected: String
        var estonian: Bool
        var testDescription: String { text }
    }

    static let lines: [Line] = {
        var estonian = false
        return corpus.split(separator: "\n").compactMap { line in
            if line.hasPrefix("##") { estonian = line.contains("Estonian"); return nil }
            let halves = String(line).components(separatedBy: " => ")
            return halves.count == 2 ? Line(text: halves[0], expected: halves[1], estonian: estonian) : nil
        }
    }()

    @Test(arguments: lines)
    func isReadAsItWasMeant(line: Line) {
        let read = Self.read(line.text)
        #expect(read.what == line.expected, "\(line.text)")
        if let estonian = read.estonian { #expect(estonian == line.estonian, "\(line.text): the wrong language") }
    }

    @Test func isLargeAndHalfEstonian() {
        #expect(Self.lines.count >= 400)
        #expect(Self.lines.filter(\.estonian).count * 2 >= Self.lines.count - 60)
        #expect(Set(Self.lines.map(\.text)).count == Self.lines.count, "a sentence stands there twice")
    }

    // MARK: Reading

    static func read(_ text: String) -> (what: String, estonian: Bool?) {
        switch LaterGrammar.parse(text, now: now, calendar: calendar) {
        case .schedule(let request, let when, let estonian)?: return (show(when) + " | " + request, estonian)
        case .watch(let watch)?:
            return ("watch " + watch.condition + (watch.followUp.map { " | " + $0 } ?? "") + (watch.reminder.map { " | remind: " + $0 } ?? ""), watch.estonian)
        case .some: return ("later", nil)
        case nil: break
        }
        if let command = CalendarCommand.phrase(text, now: now, calendar: calendar) {
            let isEstonian = command.language == .estonian
            switch command.ask {
            case .reminder(let draft):
                let due = switch draft.due { case nil: "-" case .on(let day)?: "\(day.day).\(day.month)" case .at(let date)?: show(date) }
                return ("reminder " + due + (draft.repeats == nil ? "" : " again") + " | " + draft.title, isEstonian)
            case .event(let draft):
                let time = switch draft.time { case .at(let start, _): show(start) case .days(let first, _): "\(first.day).\(first.month)" }
                return ("event " + time + (draft.repeats == nil ? "" : " again") + " | " + draft.title, isEstonian)
            default: return ("calendar", nil)
            }
        }
        return (PhraseOwnershipTests.readers(text).first { $0 != .later && $0 != .calendar }?.rawValue ?? "brain", nil)
    }

    private static func show(_ date: Date) -> String {
        let parts = calendar.dateComponents([.day, .month, .hour, .minute], from: date)
        return "\(parts.day!).\(parts.month!) " + clock(parts.hour!, parts.minute!)
    }

    private static func clock(_ hour: Int, _ minute: Int) -> String { (hour < 10 ? "0" : "") + "\(hour):" + (minute < 10 ? "0" : "") + "\(minute)" }

    private static func show(_ when: SpokenTime.When) -> String {
        switch when {
        case .once(let date, _):
            let isClock = calendar.component(.second, from: date) == 0
            return isClock ? "at " + show(date) : "in \(Int(date.timeIntervalSince(now) / 60)) min"
        case .every(.daily(let hour, let minute)): return "daily " + clock(hour, minute)
        case .every(.weekly(let days, let hour, let minute)):
            let names = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"]
            return (days == Recurrence.weekdays ? "weekdays" : days.sorted().map { names[$0 - 1] }.joined(separator: " ")) + " " + clock(hour, minute)
        case .every(.monthly(let day, let hour, let minute)): return "monthly \(day) " + clock(hour, minute)
        case .every(.interval(let minutes)): return "each \(minutes) min"
        }
    }

    // MARK: The corpus

    static let corpus = """
    ## English: once, the time last
    turn the volume up at nine => at 23.12 09:00 | turn the volume up
    turn on the heating at six => at 22.12 18:00 | turn on the heating
    turn the heating down at ten tonight => at 22.12 22:00 | turn the heating down
    start a timer for 20 minutes at nine => at 23.12 09:00 | start a timer for 20 minutes
    open the class schedule tomorrow at eight => at 23.12 08:00 | open the class schedule
    open last week's report on Monday at nine => at 28.12 09:00 | open last week's report
    open next week's plan on Friday at four => at 25.12 16:00 | open next week's plan
    send the May report to Karin on Friday at nine => at 25.12 09:00 | send the May report to Karin
    send Karin the report tomorrow at nine => at 23.12 09:00 | send Karin the report
    send Anna Tamm the invoice on Friday at four => at 25.12 16:00 | send Anna Tamm the invoice
    send an email to Karin with the report tomorrow at nine => at 23.12 09:00 | send an email to Karin with the report
    send a birthday message to mum on Friday at nine => at 25.12 09:00 | send a birthday message to mum
    send a message to my wife at five => at 22.12 17:00 | send a message to my wife
    send the slides to Karin on WhatsApp tomorrow at nine => at 23.12 09:00 | send the slides to Karin on WhatsApp
    push the send button at nine => at 23.12 09:00 | push the send button
    open the scale at nine => at 23.12 09:00 | open the scale
    close Slack in 2 hrs => in 120 min | close Slack
    play the show Friday at nine tomorrow => brain
    play Manic Monday tomorrow at eight => at 23.12 08:00 | play Manic Monday
    open Zoom at two => at 22.12 14:00 | open Zoom
    join Zoom at two => at 22.12 14:00 | join Zoom
    Start Zoom at 9:30. => at 23.12 09:30 | Start Zoom
    Launch Zoom at 2 pm => at 22.12 14:00 | Launch Zoom
    open the Zoom at two => at 22.12 14:00 | open the Zoom
    open Teams at two => at 22.12 14:00 | open Teams
    open the presentation tomorrow at nine => at 23.12 09:00 | open the presentation
    Open my presentation tomorrow at 9. => at 23.12 09:00 | Open my presentation
    open the demo at nine => at 23.12 09:00 | open the demo
    open the presentation in 20 minutes => in 20 min | open the presentation
    print the presentation tomorrow at nine => at 23.12 09:00 | print the presentation
    print the flight tickets tomorrow at nine => at 23.12 09:00 | print the flight tickets
    print the concert tickets on Friday at seven => at 25.12 07:00 | print the concert tickets
    upload the demo tonight at ten => at 22.12 22:00 | upload the demo
    export the movie tonight at ten => at 22.12 22:00 | export the movie
    download the movie tonight at ten => at 22.12 22:00 | download the movie
    play the movie tonight at nine => at 22.12 21:00 | play the movie
    play the show at nine tonight => at 22.12 21:00 | play the show
    put on the movie at nine tonight => at 22.12 21:00 | put on the movie
    put the movie on tonight at nine => at 22.12 21:00 | put the movie on
    close the call at five => at 22.12 17:00 | close the call
    run the sync at midnight => at 23.12 00:00 | run the sync
    do the sync at ten tonight => at 22.12 22:00 | do the sync
    run the demo at two => at 22.12 14:00 | run the demo
    open the meeting notes tomorrow at nine => at 23.12 09:00 | open the meeting notes
    print the meeting agenda tomorrow at half past eight => at 23.12 08:30 | print the meeting agenda
    send the meeting notes to Karin tomorrow at nine => at 23.12 09:00 | send the meeting notes to Karin
    send the presentation to Karin tomorrow at nine => at 23.12 09:00 | send the presentation to Karin
    send the demo video to Anna tomorrow at nine => at 23.12 09:00 | send the demo video to Anna
    send the call notes to Karin at five => at 22.12 17:00 | send the call notes to Karin
    send the interview notes to Karin on Friday at four => at 25.12 16:00 | send the interview notes to Karin
    send the trip photos to mum tomorrow at nine => at 23.12 09:00 | send the trip photos to mum
    send the training plan to Anna tomorrow at nine => at 23.12 09:00 | send the training plan to Anna
    send the workshop slides to everyone tomorrow at nine => at 23.12 09:00 | send the workshop slides to everyone
    send the flight details to Mark tomorrow at nine => at 23.12 09:00 | send the flight details to Mark
    send it to Anna and Mark tomorrow at nine => at 23.12 09:00 | send it to Anna and Mark
    send the report to Anna Tamm on Monday at ten => at 28.12 10:00 | send the report to Anna Tamm
    send the report to my new boss tomorrow at nine => at 23.12 09:00 | send the report to my new boss
    send the report, the slides and the invoice to Karin tomorrow at nine => at 23.12 09:00 | send the report, the slides and the invoice to Karin
    send the report to Karin by email tomorrow at nine => at 23.12 09:00 | send the report to Karin by email
    send the agenda to the dentist tomorrow at nine => at 23.12 09:00 | send the agenda to the dentist
    send this email to Anna at five => at 22.12 17:00 | send this email to Anna
    send the email tomorrow at eight => at 23.12 08:00 | send the email
    send a message to the team tomorrow at nine => at 23.12 09:00 | send a message to the team
    turn on do not disturb at ten tonight => at 22.12 22:00 | turn on do not disturb
    turn off the lights in half an hour => in 30 min | turn off the lights
    mute Slack in an hour and a half => in 90 min | mute Slack
    stop the music in 45 mins => in 45 min | stop the music
    close all windows tonight => at 22.12 19:00 | close all windows
    close Slack at 17:30 => at 22.12 17:30 | close Slack
    Quit Safari at 6 PM. => at 22.12 18:00 | Quit Safari
    lock the Mac at 9 30 => at 23.12 09:30 | lock the Mac
    open calendar at quarter to five => at 22.12 16:45 | open calendar
    could you please open Mail tomorrow at eight => at 23.12 08:00 | open Mail
    Hey Superdive, open Notes at noon, please. => at 22.12 12:00 | open Notes
    open Mail on Friday, 25 December at 16:00 => at 25.12 16:00 | open Mail
    open the budget on 5 January at nine => at 5.1 09:00 | open the budget
    send the invoice to Karin on January 5th at ten => at 5.1 10:00 | send the invoice to Karin
    print the tickets on the 28th of December at eight => at 28.12 08:00 | print the tickets
    stop recording at eleven tonight => at 22.12 23:00 | stop recording
    restart the Mac tonight at three => at 23.12 03:00 | restart the Mac
    play the news at seven tomorrow morning => at 23.12 07:00 | play the news
    mute Slack until five in ten minutes => brain
    ## English: once, the time first
    at eight play Manic Monday => at 23.12 08:00 | play Manic Monday
    tomorrow at nine send a message to mum pick up the kids at three => at 23.12 09:00 | send a message to mum pick up the kids at three
    tomorrow at nine create the meeting agenda => at 23.12 09:00 | create the meeting agenda
    tomorrow at nine cancel the gym membership => at 23.12 09:00 | cancel the gym membership
    tomorrow at nine move the presentation to the Desktop => at 23.12 09:00 | move the presentation to the Desktop
    tomorrow at nine call the dentist => at 23.12 09:00 | call the dentist
    tomorrow call the doctor at ten => at 23.12 10:00 | call the doctor
    tomorrow at nine play a video until ten => at 23.12 09:00 | play a video until ten
    December 31 at noon open the budget => at 31.12 12:00 | open the budget
    at two open Zoom => at 22.12 14:00 | open Zoom
    tomorrow at nine open the presentation => at 23.12 09:00 | open the presentation
    tomorrow open the presentation at nine => at 23.12 09:00 | open the presentation
    at nine tonight put on the movie => at 22.12 21:00 | put on the movie
    tonight at nine put on the movie => at 22.12 21:00 | put on the movie
    Tomorrow at 8, open Mail and reply to Anna. => at 23.12 08:00 | open Mail and reply to Anna
    tomorrow at nine delete the old screenshots => at 23.12 09:00 | delete the old screenshots
    tomorrow at nine delete the training video => at 23.12 09:00 | delete the training video
    tomorrow at nine move the movie to the archive => at 23.12 09:00 | move the movie to the archive
    tomorrow at nine add milk to my shopping list => at 23.12 09:00 | add milk to my shopping list
    on Friday at six add yoga to my notes => at 25.12 18:00 | add yoga to my notes
    in 20 minutes book a taxi => in 20 min | book a taxi
    in an hour cancel the download => in 60 min | cancel the download
    tomorrow cancel my subscription => at 23.12 09:00 | cancel my subscription
    tomorrow tell Anna that dinner is at seven => at 23.12 09:00 | tell Anna that dinner is at seven
    tomorrow at nine ask Anna to come on Friday at six => at 23.12 09:00 | ask Anna to come on Friday at six
    at ten tonight turn on do not disturb until seven => at 22.12 22:00 | turn on do not disturb until seven
    in ten minutes mute Slack until five => in 10 min | mute Slack until five
    on 5 January at nine open the budget => at 5.1 09:00 | open the budget
    Friday, 25 December at 16:00: send the report => at 25.12 16:00 | send the report
    at four send the report on Friday => at 25.12 16:00 | send the report
    tomorrow at nine open the report from Friday => at 23.12 09:00 | open the report from Friday
    tomorrow at eight play Manic Monday => at 23.12 08:00 | play Manic Monday
    17.30 open Mail => at 22.12 17:30 | open Mail
    the day after tomorrow at nine open Mail => at 24.12 09:00 | open Mail
    tomorrow evening close everything => at 23.12 19:00 | close everything
    ## English: again and again
    every week on Friday at four do my report => fri 16:00 | do my report
    every weekday morning at eight open Mail => weekdays 08:00 | open Mail
    every 24 hours back up my notes => each 1440 min | back up my notes
    every night at ten mute Slack until nine in the morning => daily 22:00 | mute Slack until nine in the morning
    every weekday at nine turn off notifications until lunch => weekdays 09:00 | turn off notifications until lunch
    every Monday at nine open the tasks for this week => mon 09:00 | open the tasks for this week
    every Friday at four show me what I did this week => fri 16:00 | show me what I did this week
    every Friday at five empty the trash, then quit all apps => fri 17:00 | empty the trash, then quit all apps
    send me the news every morning at seven => daily 07:00 | send me the news
    every Friday open the plans for Monday and Tuesday => fri 09:00 | open the plans for Monday and Tuesday
    every night at eleven quit everything => daily 23:00 | quit everything
    every night at eleven stop everything => daily 23:00 | stop everything
    every evening at ten stop recording => daily 22:00 | stop recording
    every weekday at five stop sharing my screen => weekdays 17:00 | stop sharing my screen
    every day at five stop streaming => daily 17:00 | stop streaming
    every night at eleven stop playing music => daily 23:00 | stop playing music
    stop recording every evening at ten => daily 22:00 | stop recording
    quit everything every night at eleven => daily 23:00 | quit everything
    every night at ten turn on do not disturb until seven => daily 22:00 | turn on do not disturb until seven
    turn on do not disturb until seven every night at ten => daily 22:00 | turn on do not disturb until seven
    every evening at ten mute Slack until morning => daily 22:00 | mute Slack until morning
    every weekday at nine turn on focus until noon => weekdays 09:00 | turn on focus until noon
    every day at noon pause notifications until one => daily 12:00 | pause notifications until one
    every night turn off the wifi until the morning => daily 22:00 | turn off the wifi until the morning
    run the sync every night at two => daily 02:00 | run the sync
    run the sync every hour => each 60 min | run the sync
    every night run the sync at two => daily 02:00 | run the sync
    do the sync every night at two => daily 02:00 | do the sync
    open the demo every morning => daily 09:00 | open the demo
    send the presentation to Karin every Friday at four => fri 16:00 | send the presentation to Karin
    send the call notes to Karin every Friday at four => fri 16:00 | send the call notes to Karin
    send the demo link to the team every Monday at nine => mon 09:00 | send the demo link to the team
    send the visit report to Karin every Friday => fri 09:00 | send the visit report to Karin
    send my location to Anna every hour => each 60 min | send my location to Anna
    send Anna a good morning message every day at eight => daily 08:00 | send Anna a good morning message
    every Friday at four, do my weekly report => fri 16:00 | do my weekly report
    Every weekday at 9 open Calendar. => weekdays 09:00 | open Calendar
    every weekday at nine thirty am open calendar and read me the first meeting => weekdays 09:30 | open calendar and read me the first meeting
    every Monday Wednesday and Friday open Slack => mon wed fri 09:00 | open Slack
    every Monday, Wednesday and Friday at ten open Slack => mon wed fri 10:00 | open Slack
    Mondays and Thursdays at nine open Slack => mon thu 09:00 | open Slack
    on weekdays at five pm close slack => weekdays 17:00 | close slack
    every evening show me what I have on Monday => daily 19:00 | show me what I have on Monday
    every Sunday at eight send Anna what's on Monday => sun 08:00 | send Anna what's on Monday
    every Monday at nine open the tasks due Friday => mon 09:00 | open the tasks due Friday
    every morning at eight play Manic Monday => daily 08:00 | play Manic Monday
    every Friday at five play Friday => fri 17:00 | play Friday
    every morning at seven tell me the weather for today and tomorrow => daily 07:00 | tell me the weather for today and tomorrow
    every morning show me the forecast for the next two days => daily 09:00 | show me the forecast for the next two days
    every Friday at four open the plan for next week => fri 16:00 | open the plan for next week
    every Friday archive the mails older than 30 days => fri 09:00 | archive the mails older than 30 days
    every morning at nine play music for 20 minutes => daily 09:00 | play music for 20 minutes
    every morning open only the unread mails => daily 09:00 | open only the unread mails
    every Monday at nine create the meeting notes => mon 09:00 | create the meeting notes
    every Monday at nine book a desk => mon 09:00 | book a desk
    every half hour check my email => each 30 min | check my email
    every half an hour check my email => each 30 min | check my email
    every two hours check the build => each 120 min | check the build
    every 90 minutes remind me to stretch => brain
    every forty five minutes check the build => each 45 min | check the build
    every hour and a half check the build => each 90 min | check the build
    check my email every 10 minutes => each 10 min | check my email
    on the 1st of every month at 9 open Numbers => monthly 1 09:00 | open Numbers
    every month on the 5th at nine send the invoices to Karin => monthly 5 09:00 | send the invoices to Karin
    every morning read me the news => daily 09:00 | read me the news
    join the standup every weekday at 9:30 => weekdays 09:30 | join the standup
    clean up my desktop every Friday at five => fri 17:00 | clean up my desktop
    at nine open Slack every weekday => weekdays 09:00 | open Slack
    ## English: a limit, an exception or another time, which a schedule can't keep
    every night at ten turn down the lights until I wake up => brain
    every day at five open Slack and at six close it => brain
    every day but Friday open Mail => brain
    every day from nine to five check my mail => brain
    twice a day check my mail => brain
    tomorrow send the report at four to Karin => brain
    tomorrow after lunch open the plan => brain
    on the 28th at nine open the plan => brain
    later open the plan => brain
    play the podcast at 8:15 => brain
    every weekday at nine open Slack but not on Friday => brain
    every day at six run the backup only on Sunday => brain
    every morning open the news but not on Sunday => brain
    every morning open the news, but not on Sundays. => brain
    every day at nine open Slack not on Sunday => brain
    every day at nine open Slack just not Sunday => brain
    every morning open the news but not on weekends => brain
    every morning open the news except Sunday => brain
    every day but Sunday open Slack => brain
    every day at nine open Mail this week => brain
    every day at nine open Mail for two weeks => brain
    every day at nine open Mail for the next two weeks => brain
    every morning open the news for a month => brain
    every morning open the news until Friday => brain
    every morning at nine open Mail until June => brain
    every hour check my email until five => brain
    check my email every hour until noon => brain
    every hour check my email today => brain
    every Friday at four do my weekly report starting next week => brain
    every Thursday at four send the agenda to Karin on Monday => brain
    every Sunday evening open the calendar on Monday => brain
    every day at five send the numbers to Karin on Friday => brain
    do my weekly report every other Friday at four => brain
    every day at nine open Mail and at five => brain
    at nine open Mail and then Slack at ten => brain
    at nine open Mail, Slack at ten and Notes at noon => brain
    tomorrow at nine open Mail and on Friday Slack => brain
    tomorrow at nine open Slack at ten => brain
    every morning at nine open Mail and in the evening close it => brain
    tomorrow open the door at midnight => brain
    open Mail at nine or ten => brain
    open Mail around five => brain
    open Mail at half six => brain
    open Mail in a bit => brain
    send the report on 24/12 at nine => brain
    send the report on 20 December at nine => brain
    stop opening Slack every morning => brain
    stop sending the report every Friday at four => brain
    do not open Mail tomorrow at nine => brain
    don't open Mail tomorrow at nine => brain
    ## English: the time is the message's or the appointment's
    send a message to my wife dinner at seven => brain
    send Anna a message in 20 minutes => brain
    send Anna see you tomorrow at nine => brain
    send a reminder to Anna tomorrow at nine => brain
    tomorrow send a message to mum pick up the kids at three => brain
    tomorrow at six add dinner with Anna at Noa => brain
    tomorrow at nine add a comment => brain
    tomorrow at nine create a meeting with Anna => brain
    tomorrow at nine cancel the call => brain
    tomorrow at nine move the call to ten => brain
    tomorrow at nine push the demo to Friday => brain
    save the date on Friday at noon => brain
    open the report for Friday at nine => brain
    open the invoice from 5 January at nine => brain
    send a message to Anna pick up the kids at three => brain
    Send a message to Anna, pick up the kids at three. => brain
    Send a message to Anna, open the door at three. => brain
    send a message to Mark new time tomorrow at ten => brain
    send a message to mum running late home at seven => brain
    send a message to mum home at seven => brain
    send a message to Mark free at five => brain
    send a message to Mark standup moved to ten => brain
    send an email to the team office closed on Friday at noon => brain
    send the message see you tomorrow at nine => brain
    send a message to Mark new time every Monday at ten => brain
    open Mail and send a message to Anna pick up the kids at three => brain
    send an email to Anna inviting her to dinner on Friday at seven => brain
    send the slides to everyone in the meeting tomorrow at nine => brain
    send the link to Anna for the call at three => brain
    tell Anna I'm there in 20 minutes => brain
    reply that I'll call tomorrow at nine => brain
    do lunch with Anna on Friday at one => brain
    do yoga at six => brain
    put lunch with Anna on Friday at one => brain
    put gym every Monday at six => brain
    push the launch to Friday at one => brain
    open the menu for dinner on Friday at seven => brain
    download the slides for the presentation tomorrow at nine => brain
    print the tickets for the concert on Friday at seven => brain
    open the meeting at four => brain
    open the invite tomorrow at nine => brain
    on Friday at six add yoga => brain
    on Friday at six add a massage => brain
    on Friday at six add yoga with Anna => brain
    on Friday at six add theatre with mum => brain
    on Friday at six put yoga in => brain
    every Monday at six add yoga => brain
    on Friday cancel lunch with Anna => brain
    on Friday move the dentist to ten => brain
    tomorrow move lunch to three => brain
    tomorrow move the presentation to ten => brain
    tomorrow cancel the gym => brain
    tomorrow cancel yoga => brain
    tomorrow change dinner to seven => brain
    on Friday at ten schedule dentist => brain
    on Friday at seven book a table for two => brain
    add yoga every Monday at six => brain
    set the zoom at 20 => brain
    turn the brightness at 20 => brain
    play the video at 2:45 => brain
    print pages 5 to 10 => brain
    download Python 3.12 => brain
    put the volume at 20 => sound
    open the report from Friday => brain
    open the recording of the call at nine => brain
    open the agenda for tomorrow morning => brain
    what do I have tomorrow at nine => calendar
    find a train to Tartu tomorrow at 8 => brain
    ## English: when something happens
    when Anna's message arrives open it => watch Anna's message arrives | open it
    when everything passes merge the PR => watch everything passes | merge the PR
    when the tests have all passed open the log => watch the tests have all passed | open the log
    tell me when the status says approved => watch the status says approved
    tell me when both are done and close the window => watch both are done | close the window
    when the build is done open the log => watch the build is done | open the log
    When the build is done, open the log. => watch the build is done | open the log
    when they finish open the log => watch they finish | open the log
    when all of them pass open the log => watch all of them pass | open the log
    when the tests all pass open the log => watch the tests all pass | open the log
    when both uploads finish open the folder => watch both uploads finish | open the folder
    when it says done open the folder => watch it says done | open the folder
    when it says complete close the window => watch it says complete | close the window
    when the status changes to done close the window => watch the status changes to done | close the window
    when the build goes through open the log => watch the build goes through | open the log
    when the export's done open the folder => watch the export's done | open the folder
    when CI turns green merge it => watch CI turns green | merge it
    once the upload is done close Chrome => watch the upload is done | close Chrome
    tell me when my online order is ready => watch my online order is ready
    tell me when the update is ready to install => watch the update is ready to install
    tell me when the export finishes and open the folder => watch the export finishes | open the folder
    remind me when the build is done to email Anna => watch the build is done | remind: email Anna
    send the file to Anna when the export finishes => watch the export finishes | send the file to Anna
    shut down the mac when the export is done => watch the export is done | shut down the mac
    let me know when Anna replies => watch Anna replies
    when the export is done, send it to Anna tomorrow at nine => brain
    when the page loads, click Sign in => brain
    tell me when the shop opens => brain
    ## English: reminders and the calendar
    remind me to call mum 17:30 => reminder 22.12 17:30 | Call mum
    remind me to call mum 5:30 => reminder 22.12 17:30 | Call mum
    remind me to call mum in 2 hrs => reminder 22.12 12:00 | Call mum
    remind me to read John 3:16 => brain
    remind me to buy 10 eggs => reminder - | Buy 10 eggs
    remind me to watch season 2 => reminder - | Watch season 2
    remind me to go to the second floor => reminder - | Go to the second floor
    remind me to clean the summer house => reminder - | Clean the summer house
    remind me to eat half the cake => reminder - | Eat half the cake
    remind me to send the first draft on Friday => reminder 25.12 | Send the first draft
    remind me on Friday 25 December at nine to call mum => reminder 25.12 09:00 | Call mum
    remind me to renew my passport by 5 May => brain
    remind me to call mum tomorrow at lunchtime => brain
    remind me to call mum tomorrow at nine => reminder 23.12 09:00 | Call mum
    remind me to call mum on 5 January => reminder 5.1 | Call mum
    remind me to call mum on January 5 at nine => reminder 5.1 09:00 | Call mum
    remind me to call mum December 24 => reminder 24.12 | Call mum
    remind me to pay the rent on the 5th of January at noon => reminder 5.1 12:00 | Pay the rent
    remind me to call mum in 45 mins => reminder 22.12 10:45 | Call mum
    remind me to call mum Friday at noon => reminder 25.12 12:00 | Call mum
    remind me to call the dentist tomorrow at nine => reminder 23.12 09:00 | Call the dentist
    remind me to book a table for seven => reminder - | Book a table for seven
    remind me to order two pizzas => reminder - | Order two pizzas
    remind me to read chapter five => reminder - | Read chapter five
    remind me to print pages 5 to 10 => reminder - | Print pages 5 to 10
    remind me to buy a winter coat => reminder - | Buy a winter coat
    remind me to take my pills with dinner => reminder - | Take my pills with dinner
    remind me every weekday at five to stretch => reminder 22.12 17:00 again | Stretch
    remind me to call mum five thirty => brain
    remind me to call mum 5 30 => brain
    remind me to call mum half six => brain
    remind me to call mum six ish => brain
    remind me to call mum sixish => brain
    remind me to call mum at sixish => brain
    remind me to call mum around six => brain
    remind me to call mum in a bit => brain
    remind me to call mum in a while => brain
    remind me to change the tyres in spring => brain
    remind me to change the tyres in the spring => brain
    remind me to renew my passport next summer => brain
    remind me to pay the rent on the fifth => brain
    remind me to call mum five thirty tomorrow => brain
    remind me to call mum at five or six => brain
    remind me at five or six to leave => brain
    remind me to call mum sometime => brain
    remind me to call mum when I get home => brain
    remind me to pay rent at the end of the month => brain
    add dentist to my calendar on Friday at ten => event 25.12 10:00 | Dentist
    add dentist on 5 January at 10 to my calendar => event 5.1 10:00 | Dentist
    add a meeting to my calendar tomorrow 10-11 => brain
    add dentist to my calendar tomorrow half five => brain
    on Friday at ten add dentist to my calendar => brain
    ## Estonian: once, the time last
    lülita küte sisse kell kuus => at 22.12 18:00 | lülita küte sisse
    keera heli maha kell kümme õhtul => at 22.12 22:00 | keera heli maha
    pane podcast käima kell kaheksa => at 23.12 08:00 | pane podcast käima
    pane arvuti magama poole tunni pärast => in 30 min | pane arvuti magama
    mängi raadiot homme hommikul => at 23.12 09:00 | mängi raadiot
    mängi loengut kell viis => at 22.12 17:00 | mängi loengut
    ava lõuna menüü kell kaksteist => at 22.12 12:00 | ava lõuna menüü
    ava reede aruanne homme kell üheksa => at 23.12 09:00 | ava reede aruanne
    ava homse koosoleku märkmed kell viis => at 22.12 17:00 | ava homse koosoleku märkmed
    ava jaanuari arve homme kell üheksa => at 23.12 09:00 | ava jaanuari arve
    saada juhatusele raport esmaspäeval kell kümme => at 28.12 10:00 | saada juhatusele raport
    saada tunnitabel palgaarvestajale reedel kell viis => at 25.12 17:00 | saada tunnitabel palgaarvestajale
    saada kiri mu abikaasale kell viis => at 22.12 17:00 | saada kiri mu abikaasale
    saada kiri Karinile ja Markole homme kell üheksa => at 23.12 09:00 | saada kiri Karinile ja Markole
    saada see kiri homme kell üheksa => at 23.12 09:00 | saada see kiri
    ava Zoom kell kaks => at 22.12 14:00 | ava Zoom
    Ava Zoom kell 14. => at 22.12 14:00 | Ava Zoom
    ava Zoom kl 9 => at 23.12 09:00 | ava Zoom
    ava Mail kl 9 => at 23.12 09:00 | ava Mail
    ava Mail kl 9.30 => at 23.12 09:30 | ava Mail
    ava Mail kell 9 30 => at 23.12 09:30 | ava Mail
    liitu Zoomiga kell kaks => at 22.12 14:00 | liitu Zoomiga
    ava esitlus homme kell üheksa => at 23.12 09:00 | ava esitlus
    ava esitlus kell üheksa => at 23.12 09:00 | ava esitlus
    Ava esitlus homme kl 9 => at 23.12 09:00 | Ava esitlus
    prindi esitlus homme kell üheksa => at 23.12 09:00 | prindi esitlus
    prindi rongipilet homme kell seitse => at 23.12 07:00 | prindi rongipilet
    ava koosoleku märkmed homme kell üheksa => at 23.12 09:00 | ava koosoleku märkmed
    mängi intervjuu kell viis => at 22.12 17:00 | mängi intervjuu
    pane film käima täna õhtul kell üheksa => at 22.12 21:00 | pane film käima
    saada aruanne Karinile homme kell 9 => at 23.12 09:00 | saada aruanne Karinile
    saada esitlus Karinile homme kell üheksa => at 23.12 09:00 | saada esitlus Karinile
    saada fail Karinile homme kell üheksa => at 23.12 09:00 | saada fail Karinile
    saada pildid Annale homme kell üheksa => at 23.12 09:00 | saada pildid Annale
    saada link Annale homme kell üheksa => at 23.12 09:00 | saada link Annale
    saada arve Karinile reedel kell kümme => at 25.12 10:00 | saada arve Karinile
    saada eelmise kuu arve raamatupidajale homme kell kümme => at 23.12 10:00 | saada eelmise kuu arve raamatupidajale
    saada kõne kokkuvõte Karinile homme kell neli => at 23.12 16:00 | saada kõne kokkuvõte Karinile
    saada Karinile nädala aruanne homme kell neli => at 23.12 16:00 | saada Karinile nädala aruanne
    saada aruanne Annale ja Karinile homme kell üheksa => at 23.12 09:00 | saada aruanne Annale ja Karinile
    saada aruanne Anna Tammele homme kell üheksa => at 23.12 09:00 | saada aruanne Anna Tammele
    saada kiri Annale kell viis => at 22.12 17:00 | saada kiri Annale
    saada kiri meie tiimile homme kell üheksa => at 23.12 09:00 | saada kiri meie tiimile
    saada kiri arstile homme kell üheksa => at 23.12 09:00 | saada kiri arstile
    saada kiri ära homme kell üheksa => at 23.12 09:00 | saada kiri ära
    saada Annale kiri homme kell üheksa => at 23.12 09:00 | saada Annale kiri
    saada see Annale homme kell üheksa => at 23.12 09:00 | saada see Annale
    saada see pilt Annale reedel kell viis => at 25.12 17:00 | saada see pilt Annale
    saada aruanne Karinile meiliga homme kell üheksa => at 23.12 09:00 | saada aruanne Karinile meiliga
    sulge Slack poole tunni pärast => in 30 min | sulge Slack
    sulge Slack tunni aja pärast => in 60 min | sulge Slack
    vaigista heli 20 minuti pärast => in 20 min | vaigista heli
    pane muusika kinni kell kümme õhtul => at 22.12 22:00 | pane muusika kinni
    lülita tuled välja täna õhtul kell üksteist => at 22.12 23:00 | lülita tuled välja
    lukusta arvuti pool viis => at 22.12 16:30 | lukusta arvuti
    taaskäivita arvuti öösel kell kolm => at 23.12 03:00 | taaskäivita arvuti
    lõpeta salvestamine kell viis => brain
    peata salvestamine kell viis => at 22.12 17:00 | peata salvestamine
    ava Netflix õhtul kell üheksa => at 22.12 21:00 | ava Netflix
    Kuule, ava palun Mail homme kell 8 => at 23.12 08:00 | ava palun Mail
    palun ava Mail homme kell 8 => at 23.12 08:00 | ava Mail
    kas sa saaksid avada Maili homme kell 8 => brain
    ava eelarve 5. jaanuaril kell üheksa => at 5.1 09:00 | ava eelarve
    ava eelarve reedel, 25. detsembril kell 16:00 => at 25.12 16:00 | ava eelarve
    prindi piletid 28. detsembril kell kaheksa => at 28.12 08:00 | prindi piletid
    ava kaust järgmisel reedel kell neli => at 1.1 16:00 | ava kaust
    ava Mail kell veerand viis => at 22.12 16:15 | ava Mail
    AVA MAIL HOMME KELL 9 => at 23.12 09:00 | AVA MAIL
    ## Estonian: once, the time first
    homme 9.30 ava plaan => at 23.12 09:30 | ava plaan
    reedel ava plaan => at 25.12 09:00 | ava plaan
    hommikul ava plaan => at 23.12 09:00 | ava plaan
    täna pärastlõunal kell kolm ava plaan => at 22.12 15:00 | ava plaan
    esmaspäeval 28. detsembril kell üheksa ava plaan => at 28.12 09:00 | ava plaan
    homme helista arstile kell kümme => at 23.12 10:00 | helista arstile
    homme kell üheksa lisa rida tabelisse => at 23.12 09:00 | lisa rida tabelisse
    homme lisa Anna gruppi => at 23.12 09:00 | lisa Anna gruppi
    homme kell üheksa tühista jõusaali leping => at 23.12 09:00 | tühista jõusaali leping
    homme kell üheksa liiguta esitlus töölauale => at 23.12 09:00 | liiguta esitlus töölauale
    homme saada aruanne Karinile kell neli => at 23.12 16:00 | saada aruanne Karinile
    homme kell üheksa saada kiri Annale et kohtume kell kümme => at 23.12 09:00 | saada kiri Annale et kohtume kell kümme
    reedel kell üheksa ütle tiimile et kontor on kinni => at 25.12 09:00 | ütle tiimile et kontor on kinni
    kell kaks ava Zoom => at 22.12 14:00 | ava Zoom
    homme kell üheksa ava esitlus => at 23.12 09:00 | ava esitlus
    Homme kl 9 ava Mail => at 23.12 09:00 | ava Mail
    homme kl 9.30 ava Mail => at 23.12 09:30 | ava Mail
    kl 17 sulge Slack => at 22.12 17:00 | sulge Slack
    17.30 ava Mail => at 22.12 17:30 | ava Mail
    homme ava esitlus kell üheksa => at 23.12 09:00 | ava esitlus
    homme ava Mail kl 9 => at 23.12 09:00 | ava Mail
    kell neli saada aruanne reedel => at 25.12 16:00 | saada aruanne
    täna õhtul kell üheksa pane film käima => at 22.12 21:00 | pane film käima
    homme kell üheksa kustuta vanad ekraanipildid => at 23.12 09:00 | kustuta vanad ekraanipildid
    homme kell üheksa kustuta koosoleku märkmed => at 23.12 09:00 | kustuta koosoleku märkmed
    homme kell üheksa lisa piim ostunimekirja => at 23.12 09:00 | lisa piim ostunimekirja
    reedel kell kuus lisa trenn nimekirja => at 25.12 18:00 | lisa trenn nimekirja
    homme kell üheksa lisa kokkuvõte dokumenti => at 23.12 09:00 | lisa kokkuvõte dokumenti
    homme kell üheksa märgi kirjad loetuks => at 23.12 09:00 | märgi kirjad loetuks
    homme helista emale => at 23.12 09:00 | helista emale
    homme kell kaheksa helista arstile => at 23.12 08:00 | helista arstile
    homme kell üheksa ütle Annale, et jõuan kell kümme => at 23.12 09:00 | ütle Annale, et jõuan kell kümme
    täna õhtul kell kümme lülita sisse mitte segada kuni kella seitsmeni => at 22.12 22:00 | lülita sisse mitte segada kuni kella seitsmeni
    poole tunni pärast sulge Slack => in 30 min | sulge Slack
    pooleteise tunni pärast sulge Slack => in 90 min | sulge Slack
    nädala pärast ava plaan => at 29.12 09:00 | ava plaan
    5. jaanuaril kell üheksa ava eelarve => at 5.1 09:00 | ava eelarve
    reedel, 25. detsembril kell 16:00 saada aruanne => at 25.12 16:00 | saada aruanne
    esmaspäeva hommikul kell üheksa ava Jira => at 28.12 09:00 | ava Jira
    homme õhtul sulge kõik => at 23.12 19:00 | sulge kõik
    siis homme kell 8 ava Mail ja vasta Annale => at 23.12 08:00 | ava Mail ja vasta Annale
    ## Estonian: again and again
    igal tööpäeva hommikul kell kaheksa ava Mail => weekdays 08:00 | ava Mail
    tööpäeva hommikuti ava Mail => weekdays 09:00 | ava Mail
    tööpäevadel kell kaheksa ava Mail => weekdays 08:00 | ava Mail
    iga nädala reedel kell neli tee aruanne => fri 16:00 | tee aruanne
    teisipäeviti pool neli ava Jira => tue 15:30 | ava Jira
    iga kuu viimasel päeval ava eelarve => monthly 31 09:00 | ava eelarve
    igal kuul 15. kuupäeval maksa arved => monthly 15 09:00 | maksa arved
    iga 24 tunni järel tee varukoopia => each 1440 min | tee varukoopia
    igal õhtul kell kümme vaigista Slack homseni => daily 22:00 | vaigista Slack homseni
    igal õhtul kell kümme vaigista Slack kuni homme hommikuni => daily 22:00 | vaigista Slack kuni homme hommikuni
    igal hommikul ütle mulle mis mul täna kalendris on => daily 09:00 | ütle mulle mis mul täna kalendris on
    igal õhtul kell kuus tee kokkuvõte lugemata kirjadest => daily 18:00 | tee kokkuvõte lugemata kirjadest
    igal reedel kell viis tühjenda prügikast ja sulge kõik => fri 17:00 | tühjenda prügikast ja sulge kõik
    saada mulle uudised igal hommikul kell seitse => daily 07:00 | saada mulle uudised
    pane kõik aknad kinni igal õhtul kell üksteist => daily 23:00 | pane kõik aknad kinni
    iga 30 minuti järel kontrolli postkasti => each 30 min | kontrolli postkasti
    iga kahe tunni tagant kontrolli postkasti => each 120 min | kontrolli postkasti
    iga poole tunni tagant kontrolli postkasti => each 30 min | kontrolli postkasti
    kontrolli meili iga 10 minuti järel => each 10 min | kontrolli meili
    kontrolli meili iga poole tunni järel => each 30 min | kontrolli meili
    iga tunni tagant kontrolli meili => each 60 min | kontrolli meili
    iga tunni aja tagant kontrolli meili => each 60 min | kontrolli meili
    iga pooleteise tunni järel kontrolli meili => each 90 min | kontrolli meili
    iga kahekümne viie minuti järel kontrolli ehitust => each 25 min | kontrolli ehitust
    iga pool tundi kontrolli meili => each 30 min | kontrolli meili
    iga pooltund kontrolli meili => each 30 min | kontrolli meili
    iga veerand tunni järel kontrolli meili => each 15 min | kontrolli meili
    iga tund kontrolli meili => each 60 min | kontrolli meili
    iga 30 minutit kontrolli postkasti => each 30 min | kontrolli postkasti
    igal õhtul kell kümme lõpeta salvestamine => daily 22:00 | lõpeta salvestamine
    igal õhtul kell kümme peata salvestamine => daily 22:00 | peata salvestamine
    igal reedel kell viis lõpeta jagamine => fri 17:00 | lõpeta jagamine
    igal õhtul lõpeta mängimine => daily 19:00 | lõpeta mängimine
    igal õhtul kell üksteist sulge kõik => daily 23:00 | sulge kõik
    igal õhtul kell kümme vaigista heli kuni hommikuni => daily 22:00 | vaigista heli kuni hommikuni
    vaigista heli kuni hommikuni igal õhtul kell kümme => daily 22:00 | vaigista heli kuni hommikuni
    igal õhtul kell kümme lülita sisse mitte segada kuni kella seitsmeni => daily 22:00 | lülita sisse mitte segada kuni kella seitsmeni
    igal tööpäeval kell 9 vaigista Slack kuni lõunani => weekdays 09:00 | vaigista Slack kuni lõunani
    igal reedel kell neli tee nädala aruanne => fri 16:00 | tee nädala aruanne
    igal reedel tee nädala aruanne kell neli => fri 16:00 | tee nädala aruanne
    igal reedel kl 16 tee nädala aruanne => fri 16:00 | tee nädala aruanne
    Igal tööpäeval kell 9 ava Kalender. => weekdays 09:00 | ava Kalender
    ava Kalender igal tööpäeval kl 9 => weekdays 09:00 | ava Kalender
    tööpäeviti kell pool kümme ava Slack => weekdays 09:30 | ava Slack
    hommikuti ava uudised => daily 09:00 | ava uudised
    igal hommikul kell seitse loe mulle uudised ette => daily 07:00 | loe mulle uudised ette
    igal esmaspäeval ja reedel kell kümme ava Slack => mon fri 10:00 | ava Slack
    igal esmaspäeval kolmapäeval ja reedel ava Slack => mon wed fri 09:00 | ava Slack
    igal õhtul näita mulle mis mul esmaspäeval on => daily 19:00 | näita mulle mis mul esmaspäeval on
    igal hommikul mängi reedet => daily 09:00 | mängi reedet
    saada nädala aruanne Karinile igal reedel kell neli => fri 16:00 | saada nädala aruanne Karinile
    saada Karinile nädala aruanne igal reedel kell neli => fri 16:00 | saada Karinile nädala aruanne
    saada esitlus Karinile igal reedel kell neli => fri 16:00 | saada esitlus Karinile
    saada kõne kokkuvõte Karinile igal reedel kell neli => fri 16:00 | saada kõne kokkuvõte Karinile
    saada arved Karinile iga kuu 1. kuupäeval => monthly 1 09:00 | saada arved Karinile
    iga kuu 5. kuupäeval kell 9 saada arved Karinile => monthly 5 09:00 | saada arved Karinile
    igal öösel kell kaks käivita sünkroonimine => daily 02:00 | käivita sünkroonimine
    käivita sünkroonimine igal öösel kell kaks => daily 02:00 | käivita sünkroonimine
    igal esmaspäeval kell üheksa loo koosoleku märkmed => mon 09:00 | loo koosoleku märkmed
    kell üheksa ava Slack igal tööpäeval => weekdays 09:00 | ava Slack
    igal hommikul ava mail ja kalender => daily 09:00 | ava mail ja kalender
    igal reedel kustuta failid mis on vanemad kui 30 päeva => fri 09:00 | kustuta failid mis on vanemad kui 30 päeva
    ## Estonian: a limit, an exception or another time
    igal õhtul kell kümme keera tuled hämaraks kuni ma ärkan => brain
    iga päev kell viis ava Slack ja kell kuus sulge see => brain
    homme saada aruanne kell neli Karinile => brain
    kaks korda päevas kontrolli meili => brain
    homme pärast lõunat ava plaan => brain
    homme umbes kell üheksa ava plaan => brain
    hiljem ava plaan => brain
    iga aasta 5. jaanuaril ava eelarve => brain
    igal tööpäeval kell viis sulge Slack aga mitte reedel => brain
    igal tööpäeval kell üheksa ava Slack, aga mitte reedel => brain
    igal hommikul kell üheksa ava uudised aga mitte pühapäeval => brain
    igal hommikul ava uudised, aga pühapäeval ära ava => brain
    iga päev kell kuus tee varukoopia ainult pühapäeval => brain
    iga päev kell kuus tee varukoopia ainult tööpäeviti => brain
    igal hommikul ava uudised mitte nädalavahetusel => brain
    igal hommikul ava uudised välja arvatud pühapäeval => brain
    igal hommikul ava uudised sel nädalal => brain
    igal hommikul ava uudised kaks nädalat => brain
    igal hommikul ava uudised järgmised kaks nädalat => brain
    igal hommikul kell 9 ava Mail kuni reedeni => brain
    igal hommikul ava uudised reedeni => brain
    igal hommikul ava Mail kuni juunini => brain
    kontrolli meili iga tund kella viieni => brain
    iga tund kontrolli meili kuni kella viieni => brain
    iga tund kontrolli meili täna => brain
    igal pühapäeval kell kuus ava kalender esmaspäeval => brain
    igal neljapäeval kell neli saada aruanne Karinile esmaspäeval => brain
    tee nädala aruanne igal teisel reedel kell neli => brain
    kell üheksa ava Mail ja kell kümme Slack => brain
    kell üheksa ava Mail ja kümnest Slack => brain
    homme kell üheksa ava Mail ja reedel Slack => brain
    igal hommikul kell üheksa ava Mail ja õhtul sulge see => brain
    homme kell üheksa või kümme ava Mail => brain
    ava Mail kella viie paiku => brain
    ava Mail viieks => brain
    ava Mail umbes kell viis => brain
    sulge Safari paari tunni pärast => brain
    saada aruanne hiljemalt reedel kell viis => brain
    lõpeta Slacki avamine igal hommikul => brain
    peata Maili avamine igal hommikul => brain
    ära ava Maili homme kell üheksa => brain
    saada aruanne 24.12 kell 9 => brain
    ## Estonian: the time is the message's or the appointment's
    saada kiri mu abikaasale õhtusöök kell seitse => brain
    saada meeldetuletus Annale homme kell üheksa => brain
    homme kell üheksa loo koosolek Annaga => brain
    homme kell üheksa kustuta koosolek Annaga => brain
    homme kell üheksa tühista kõne => brain
    homme kell üheksa liiguta kõne kella kümneks => brain
    homme kell üheksa liiguta esitlus reedele => brain
    homme kell üheksa tee trenni => brain
    homme kell üheksa lisa kommentaar => brain
    homme kell kuus lisa õhtusöök Annaga Noas => brain
    pane äratus homme kell seitse => brain
    pane kirja et homme kell kuus on trenn => brain
    Saada kiri Annale, kohtume homme kell üheksa. => brain
    saada kiri Annale kohtume homme kell üheksa => brain
    saada kiri Annale kohtume kell viis => brain
    saada kiri Annale kohtume igal reedel kell viis => brain
    saada kiri Annale jõuan koju kell viis => brain
    saada kiri Annale jõuan kl 5 => brain
    saada kiri Annale palun helista mulle homme kell üheksa => brain
    Saada kiri Annale, palun helista mulle homme kell üheksa. => brain
    saada kiri Annale lasteaed suletakse kell viis => brain
    saada kiri Annale lapsed vaja ära tuua kell kolm => brain
    saada kiri Annale tule kell seitse => brain
    saada kiri tiimile kontor suletud reedel kell viis => brain
    saada kiri tiimile kontor kinni homme hommikul => brain
    saada kiri Annale koosolek on kell viis => brain
    saada sõnum Annale kohtume kell viis => brain
    saada Annale sõnum kohtume kell viis => brain
    saada Annale kohtume kell viis => brain
    saada see link Annale kõneks kell kolm => brain
    saada kiri Annale, et lõuna on homme kell üks => brain
    saada kutse Annale homme kell üheksa => brain
    ava Mail ja saada kiri Annale kohtume kell viis => brain
    homme saada kiri Annale kohtume kell üheksa => brain
    prindi slaidid esitluseks homme kell üheksa => brain
    prindi piletid kontserdile reedel kell seitse => brain
    laadi alla slaidid esitluse jaoks homme kell üheksa => brain
    tee kõne Annaga homme kell kolm => brain
    pane lõuna Annaga reedel kell üks => brain
    pane trenn igal esmaspäeval kell kuus => brain
    reedel kell kümme lisa arst => brain
    reedel kell kuus lisa juuksur => brain
    reedel kell kuus lisa jooga => brain
    reedel kl 18 lisa jooga => brain
    reedel kell kuus lisa massaaž => brain
    reedel kell kuus lisa trenn => brain
    reedel kell kuus lisa õhtusöök emaga => brain
    igal esmaspäeval kell kuus lisa trenn => brain
    reedel kell kuus pane kirja jooga => brain
    reedel kell kuus pane kino kirja => brain
    homme tühista trenn => brain
    homme tühista lõuna Annaga => brain
    reedel liiguta hambaarst kella kümneks => brain
    reedel muuda õhtusöök kella kaheksaks => brain
    homme lükka lõuna kella kolmeks => brain
    reedel kell kümme lisa hambaarst kalendrisse => brain
    homme kell kaks broneeri laud kahele => brain
    ava koosolek kell neli => brain
    otsi rong homme kell 8 => brain
    ütle Annale et jõuan 20 minuti pärast => brain
    kirjuta Annale et tulen homme kell 9 => brain
    ava aruanne mille Anna saatis kell üheksa => brain
    prindi leheküljed 5 kuni 10 => brain
    pane heli 20 peale => sound
    ## Estonian: when something happens
    kui Anna kiri saabub ava see => watch Anna kiri saabub | ava see
    kui kõik testid läbivad ava logi => watch kõik testid läbivad | ava logi
    kui staatus muutub valmis ava logi => watch staatus muutub valmis | ava logi
    kui mõlemad on valmis sulge aken => watch mõlemad on valmis | sulge aken
    kui failid on lõpuks üles laaditud ava kaust => watch failid on lõpuks üles laaditud | ava kaust
    anna teada kui nad on lõpetanud => watch nad on lõpetanud
    kui fail on alla laaditud ava see => watch fail on alla laaditud | ava see
    Kui fail on alla laaditud, ava see. => watch fail on alla laaditud | ava see
    kui kõik on alla laaditud ava kaust => watch kõik on alla laaditud | ava kaust
    kui kõik failid on alla laaditud ava kaust => watch kõik failid on alla laaditud | ava kaust
    kui pildid on üles laaditud sulge Chrome => watch pildid on üles laaditud | sulge Chrome
    kui testid lähevad läbi ava logi => watch testid lähevad läbi | ava logi
    kui testid läksid läbi ava logi => watch testid läksid läbi | ava logi
    kui testid lähevad läbi tee merge => watch testid lähevad läbi | tee merge
    kui failid said valmis ava kaust => watch failid said valmis | ava kaust
    kui pildid saavad valmis ava kaust => watch pildid saavad valmis | ava kaust
    kui testid olid valmis ava logi => watch testid olid valmis | ava logi
    kui testid lähevad roheliseks ava logi => watch testid lähevad roheliseks | ava logi
    kui eksport on valmis siis ava kaust => watch eksport on valmis | ava kaust
    kui eksport valmis on ava kaust => watch eksport valmis on | ava kaust
    kui eksport valmib ava kaust => watch eksport valmib | ava kaust
    kui ehitus on valmis, ava logi => watch ehitus on valmis | ava logi
    kui Anna vastab ava vestlus => watch Anna vastab | ava vestlus
    anna teada kui testid on läbi => watch testid on läbi
    anna teada, kui failid on alla laaditud ja ava kaust => watch failid on alla laaditud | ava kaust
    anna teada, kui uuendus on valmis paigaldamiseks => watch uuendus on valmis paigaldamiseks
    sulge Chrome kui pildid on üles laaditud => watch pildid on üles laaditud | sulge Chrome
    kui ehitus on valmis, ava logi homme kell üheksa => brain
    kui palju see maksab => brain
    kui leht on laetud, vajuta Logi sisse => brain
    ## Estonian: reminders and the calendar
    tuleta mulle meelde 17.30 jaama minna => reminder 22.12 17:30 | Jaama minna
    tuleta mulle meelde 24.12 kinke osta => brain
    tuleta mulle meelde osta 10 muna kell 17 => reminder 22.12 17:00 | Osta 10 muna
    tuleta mulle meelde viis arvet maksta => reminder - | Viis arvet maksta
    tuleta mulle meelde lugeda peatükk viis => reminder - | Lugeda peatükk viis
    tuleta mulle meelde talverehvid tellida => reminder - | Talverehvid tellida
    tuleta mulle meelde teisel korrusel aken sulgeda => reminder - | Teisel korrusel aken sulgeda
    tuleta mulle meelde osta kingitus emadepäevaks => reminder - | Osta kingitus emadepäevaks
    tuleta mulle meelde homme lõunaks arve maksta => brain
    tuleta mulle meelde helistada emale emadepäeval => brain
    tuleta mulle meelde reedeks aruanne teha => brain
    tuleta mulle meelde pärast tööd piima osta => brain
    tuleta mulle meelde kl 9 arve maksta => reminder 23.12 09:00 | Arve maksta
    tuleta mulle meelde homme kl 9 arve maksta => reminder 23.12 09:00 | Arve maksta
    Tuleta mulle homme kl 9 meelde arve maksta. => reminder 23.12 09:00 | Arve maksta
    tuleta mulle meelde kl 9.30 arve maksta => reminder 23.12 09:30 | Arve maksta
    tuleta mulle meelde arve maksta kl 9 => reminder 23.12 09:00 | Arve maksta
    tuleta mulle meelde homme kell 9 30 arve maksta => reminder 23.12 09:30 | Arve maksta
    tuleta mulle homme kell üheksa meelde emale helistada => reminder 23.12 09:00 | Emale helistada
    tuleta mulle meelde helistada arstile homme kell kümme => reminder 23.12 10:00 | Helistada arstile
    tuleta mulle meelde hambaarstile helistada reedel => reminder 25.12 | Hambaarstile helistada
    tuleta mulle meelde 5. jaanuaril arve maksta => reminder 5.1 | Arve maksta
    tuleta mulle meelde emale helistada 5. jaanuaril kell üheksa => reminder 5.1 09:00 | Emale helistada
    tuleta mulle meelde pool 5 jaama minna => reminder 22.12 16:30 | Jaama minna
    tuleta mulle meelde kaks piima osta => reminder - | Kaks piima osta
    tuleta mulle meelde broneerida laud kahele => reminder - | Broneerida laud kahele
    tuleta mulle meelde rentida auto kaheks päevaks => reminder - | Rentida auto kaheks päevaks
    tuleta mulle meelde koosolekul rahast rääkida => reminder - | Koosolekul rahast rääkida
    tuleta mulle meelde kell viis läbi vaadata leping => reminder 22.12 17:00 | Läbi vaadata leping
    tuleta mulle igal reedel kl 16 meelde aruanne saata => reminder 25.12 16:00 again | Aruanne saata
    tuleta mulle meelde viieks jaama minna => brain
    tuleta mulle meelde poole viieks jaama minna => brain
    tuleta mulle meelde kella viieks jaama minna => brain
    tuleta mulle meelde üheksaks tööle minna => brain
    tuleta mulle meelde viie paiku emale helistada => brain
    tuleta mulle meelde kella viie paiku emale helistada => brain
    tuleta mulle meelde kevadel rehvid vahetada => brain
    tuleta mulle meelde talvel autot soojendada => brain
    tuleta mulle meelde viiendal arve maksta => brain
    tuleta mulle meelde 5ndal arve maksta => brain
    tuleta mulle meelde kahekümne neljandal kinke osta => brain
    tuleta mulle meelde kell viis ja kuus ravimit võtta => brain
    tuleta mulle meelde kell viis või kuus helistada => brain
    tuleta mulle meelde kell viis läbi viisteist jaama minna => brain
    tuleta mulle meelde vana-aastaõhtul šampust osta => brain
    tuleta mulle meelde õhtupoole emale helistada => brain
    tuleta mulle meelde lähipäevil arve maksta => brain
    tuleta mulle meelde koju jõudes pesu panna => brain
    tuleta mulle meelde natukese aja pärast emale helistada => brain
    tuleta mulle meelde kuu lõpus arve maksta => brain
    lisa kalendrisse hambaarst reedel kell 10 => event 25.12 10:00 | Hambaarst
    lisa kalendrisse hambaarst homme kl 10 => event 23.12 10:00 | Hambaarst
    lisa kalendrisse hambaarst 5. jaanuaril kell 10 => event 5.1 10:00 | Hambaarst
    lisa kalendrisse homme koosolek 10-11 => brain
    lisa kalendrisse homme koosolek 10 11 => brain
    lisa kalendrisse hambaarst homme poole viieks => brain
    lisa kalendrisse hambaarst homme kella viie paiku => brain
    """
}
