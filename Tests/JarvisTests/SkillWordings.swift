import Foundation

/// About a thousand things people say, for `SkillLanguageTests`: requests about skills in all sorts of wordings, and ordinary
/// commands that must stay ordinary. Written by someone who had not seen the code that reads them.
///
/// A request is "what it is|the skill's name|the new name|the words"; the saved skills are `SkillWordings.saved`.
enum SkillWordings {
    static let saved = ["morning setup", "standup", "weekly report", "budget", "focus mode", "invoice Anna"]

    static let requests = """
    save|end of day||save that as a skill called end of day
    save|||make this a skill
    save|||Benson turn what we just did into a skill
    save|ship the build||can you remember that as a skill named ship the build
    save|client kickoff||um save the last two things as a skill called client kickoff
    save|lunch break||I want a skill out of this, call it lunch break
    save|photo backup||create a skill from what you just did and name it photo backup
    save|call with mom||add a new skill called call with mom from what we just did
    save|||that was great, keep it as a skill please
    save|inbox zero||please make an inbox zero skill out of that
    save|gym playlist||could you save those steps as my gym playlist skill
    save|Friday cleanup||let's make that a skill, name it Friday cleanup
    save|podcast prep||Benson learn this as a skill called podcast prep
    save|||store what just happened as a skill
    save|tidy desktop||can we turn that into a skill called tidy desktop
    save|||save the last three steps as a skill
    save|rent reminder||okay so I'm gonna want to do this again, so make it a skill called rent reminder
    save|screenshot to Slack||save this skill as screenshot to Slack
    save|deep work||make a skill called deep work from that
    save|||hey Benson can you make what I just asked for a skill
    save|team lunch order||save this whole thing as a skill and call it team lunch order
    save|new client folder||I'd like to save that as a skill, the name should be new client folder
    save|invoice Marcus||make a skill of the last thing we did, call it invoice Marcus
    save|bedtime||add that to my skills as bedtime
    save|expenses||uh can you make like a skill for that called expenses
    save|travel mode||save as skill, name, travel mode
    save|||remember how you did that and save it as a skill
    save|code review||would you mind turning those last two things into a skill called code review
    save|||that should be a skill Benson
    save|water the plants||make that last one a skill named water the plants
    save|stream setup||create the skill stream setup from this
    save|quarterly numbers||save what we did just now as a new skill, let's call it quarterly numbers please
    run|morning setup||run morning setup
    run|standup||do my standup skill
    run|focus mode||Benson start focus mode
    run|weekly report||can you run the weekly report skill
    run|invoice Anna||run invoice Anna please
    run|budget||use the budget skill
    run|morning setup||um run mourning setup
    run|morning setup||let's do the morning setup
    run|standup||please run stand up
    run|weekly report||go ahead and run the weekly report
    run|standup||kick off standup for me
    run|focus mode||time for focus mode, run it
    run|invoice Anna||do the invoice Anna skill again
    run|morning setup||hey Benson could you do morning setup now
    run|budget||run my skill called budget
    run|focus mode||run the focus mode skill one more time
    run|invoice Anna||I need you to run the invoice Anna skill
    run|morning setup||morning setup please Benson
    run|standup||fire up the standup skill
    run|weekly report||execute weekly report
    run|invoice Anna||run invoice Ana
    run|morning setup||use my morning setup skill to get me started
    run|weekly report||run weekly reports
    run|budget||run that budget skill again would you
    run|focus mode||start my focus mode skill
    run|standup||okay Benson, standup skill, go
    list|||what skills do I have
    list|||list my skills
    list|||show me all the skills I've saved
    list|||which skills do you know Benson
    list|||can you tell me my saved skills
    list|||read out my skills
    list|||um what are my skills again
    rename|standup|daily sync|rename standup to daily sync
    rename|budget|monthly money|change the name of the budget skill to monthly money
    rename|weekly report|Friday wrap up|call the weekly report skill Friday wrap up instead
    rename|invoice Anna|bill Anna|can you rename invoice Anna to bill Anna
    rename|focus mode|heads down|rename the skill focus mode to heads down
    rename|morning setup|wake up routine|Benson I want morning setup to be called wake up routine
    rename|standup|team check in|the standup skill should be named team check in from now on
    rename|morning setup|start the day|please rename my mourning setup skill to start the day
    delete|budget||delete the budget skill
    delete|standup||get rid of the standup skill
    delete|invoice Anna||remove invoice Anna from my skills
    delete|weekly report||Benson forget the weekly report skill
    delete|focus mode||I don't need the focus mode skill anymore, delete it
    delete|morning setup||can you delete my skill called morning setup
    delete|budget||throw away the skill named budget
    delete|standup||delete the stand up skill please
    delete|weekly report||erase the weekly report skill
    describe|morning setup||what does morning setup do
    describe|weekly report||what's in the weekly report skill
    describe|focus mode||tell me what the focus mode skill does
    describe|invoice Anna||Benson what steps are in invoice Anna
    automatic_on|standup||run the standup skill automatically from now on
    automatic_on|focus mode||turn on automatic for focus mode
    automatic_off|budget||stop running budget automatically
    automatic_off|weekly report||turn automatic off for the weekly report skill
    save|||can you make a skill for this
    save|wind down||save this one as a skill, call it wind down
    save|upload footage||make the thing we just did a skill named upload footage
    save|||Benson I'll be doing that a lot, can you save it as a skill
    save|dog walk||put that in my skills under dog walk
    save|school run||build a skill called school run out of those steps
    save|||take the last two things and make them one skill
    save|client handoff||can I have that as a skill, name it client handoff
    save|launch day||please save everything we just did as a skill named launch day
    save|meeting notes||make a meeting notes skill from this
    save|payroll||so um that whole thing, save it as a skill called payroll
    save|movie night||call it movie night and save it as a skill
    save|tweet the link||Benson new skill from that, name it tweet the link
    save|||I want to keep what you did there as a skill
    save|grocery order||hang on to that as a skill called grocery order
    save|||add what just happened to my skills
    save|onboard a contractor||let's save the last four steps as a skill called onboard a contractor
    save|photo edit||from what we just did make me a skill called photo edit
    save|laundry timer||save that as my, uh, laundry timer skill
    save|back up the site||is it possible to save that as a skill named back up the site
    save|text the landlord||ok perfect, now make that into a skill and name it text the landlord
    save|||the last thing you did, save it as a skill
    save|gaming setup||save it as a skill with the name gaming setup
    save|Sunday review||learn that, and make it a skill called Sunday review
    save|check flights||set this up as a skill named check flights, thanks
    save|||that's a keeper, make a skill from it
    save|pay the nanny||I'd love a skill that does what we just did, call it pay the nanny
    save|morning pages||record those last couple of things as a skill called morning pages
    save|interview prep||can you please name this skill interview prep and save it
    save|||make skill out of this Benson
    save|release notes||save what you just did for me as a skill titled release notes
    save|close up shop||would you create a skill with those last two steps, call it close up shop
    run|budget||Benson do the budget skill
    run|focus mode||run focus mode
    run|standup||start standup
    run|invoice Anna||please do invoice Anna now
    run|morning setup||could you go through my morning setup for me
    run|weekly report||run the skill weekly report
    run|focus mode||use skill focus mode
    run|standup||hit the standup skill
    run|budget||would you run budget for me
    run|morning setup||I'm at my desk, run the morning setup skill
    run|weekly report||let's run weekly report
    run|weekly report||do weekly report again Benson
    run|morning setup||run the mourning set up skill
    run|focus mode||run focus mod
    run|invoice Anna||trigger invoice Anna
    run|standup||can you do the stand up skill real quick
    run|standup||it's time, run standup
    run|weekly report||use my weekly report skill now
    run|invoice Anna||get the invoice Anna skill going
    run|morning setup||launch morning setup
    run|budget||hey can you uh run the budget skill
    run|invoice Anna||repeat the invoice Anna skill
    run|focus mode||put on the focus mode skill
    run|morning setup||I want to use the morning setup skill
    run|weekly report||perform the weekly report skill please
    run|budget||budget skill please
    list|||show my skills
    list|||do I have any skills saved
    list|||Benson name all the skills you have
    list|||give me a list of every skill
    list|||how many skills have I saved and what are they
    list|||open my skills list
    list|||let me hear the skills you've learned so far
    rename|budget|household money|rename the budget skill to household money
    rename|standup|morning huddle|change the standup skill's name to morning huddle
    rename|focus mode|quiet time|can you give the focus mode skill a new name, quiet time
    rename|weekly report|Monday numbers|rename weekly report as Monday numbers
    rename|invoice Anna|Anna billing|I don't like the name invoice Anna, rename it to Anna billing
    rename|morning setup|coffee time|instead of morning setup call that skill coffee time
    rename|standup|scrum|let's rename the stand up skill to scrum
    rename|weekly report|status update|Benson rename my skill weekly report to status update please
    delete|invoice Anna||delete skill invoice Anna
    delete|morning setup||remove the morning setup skill
    delete|standup||can you forget the standup skill please
    delete|weekly report||drop the weekly report skill, I never use it
    delete|budget||I want the budget skill gone
    delete|focus mode||take focus mode out of my skills
    delete|morning setup||delete the mourning setup skill Benson
    delete|invoice Anna||please get that invoice Anna skill off my skills list
    delete|focus mode||focus mode skill, scrap it
    describe|standup||what happens when I run standup
    describe|budget||explain what the budget skill does
    describe|invoice Anna||describe the invoice Anna skill
    describe|weekly report||remind me what weekly report does Benson
    automatic_on|morning setup||let the morning setup skill run automatically
    automatic_on|budget||make budget automatic
    automatic_off|standup||I don't want standup to run automatically anymore
    automatic_off|invoice Anna||disable automatic on the invoice Anna skill
    save|closing time||Nice. Save that as a skill. Call it closing time.
    save|expense receipts||Okay, this needs to become a skill. Name it expense receipts.
    save|Vacation album||Benson, that thing you just did with the photos, could you store it as a skill? Vacation album would be a good name for it.
    save|||You know what, I do this every single day, just make it a skill.
    save|grade homework||If it's not too much trouble, I'd like a skill made from the last two steps. Let's go with the name grade homework.
    save|trash day||Save skill. Name is trash day.
    save|new hire laptop||Bundle up the last five steps into a skill called new hire laptop, would you?
    save|tea break||Let's have a skill for that, shall we, and we'll call it tea break.
    save|||Ooh, that was handy. Can that be a skill?
    save|supplier check in||Benson, uh, so the stuff we did just now, the emailing and everything, I want that as a skill called, um, supplier check in.
    save|month end close||Make everything since I opened Excel into a skill named month end close.
    save|||Right, skill it. I mean, save it as a skill.
    save|Tuesday newsletter||I'd be grateful if you could save that whole routine as a skill under the name Tuesday newsletter.
    save|open house||Save that sequence as a skill. Hmm, what to call it. Let's say open house.
    save|||Wait, before I forget, make a skill from that.
    save|pack for travel||Okay, skill called pack for travel, made from what you just did.
    save|||Don't lose that. Save it as a skill so I can use it tomorrow.
    save|warm up||Can that last bit be a skill called warm up, please, Benson?
    save|publish blog post||Create a skill named publish blog post. Use what we just did.
    save|book club email||What you just did is going to be my book club email skill, so save it.
    save|Biscuit||Package that up as a skill for me and give it the name Biscuit.
    save|School lunches||My wife does this every week so let's make it a skill. School lunches is what I'd call it.
    save|||Save these steps as a skill. No name yet.
    save|Quick invoice||Hey Benson, make that last thing a skill. Quick invoice, that's the name.
    save|reset the router||That worked perfectly, so, um, yeah, commit it to memory as a skill called reset the router.
    save|film log||Please could the previous two actions be saved as a skill called film log?
    save|label shipments||I'd rather not repeat all that by hand every time. Would you turn it into a skill called label shipments?
    save|studio lights||Let's call this one studio lights. Save it as a skill.
    save|Q4 forecast||Save as a skill titled Q4 forecast.
    save|family photos to Drive||Make us a skill from the last three things, and the name is family photos to Drive.
    run|morning setup||Morning, Benson. Run my morning setup, would you?
    run|morning setup||I just sat down. Can we get the morning setup skill going?
    run|morning setup||Okay, uh, the warning setup skill. Run that one.
    run|morning setup||Morning set up, run it.
    run|standup||Run the stand-up skill before my ten o'clock.
    run|standup||We've got five minutes, so run standup, please.
    run|standup||Would it be possible to run stand up for me, Benson?
    run|standup||The standup skill, can you do that one now?
    run|weekly report||It's Friday. Run the weekly report skill.
    run|weekly report||Weekly report next. Run it when you're ready.
    run|weekly report||Run the weakly report skill.
    run|weekly report||I could use the weekly report skill right about now. Go ahead and run it.
    run|budget||Budget skill. Now.
    run|budget||Do me a favor and run my budget skill.
    run|budget||Benson, let's see, um, run the, um, the budget skill.
    run|focus mode||Too many distractions today. Start the focus mode skill.
    run|focus mode||Kick in my focus mode skill, please.
    run|focus mode||Run focused mode.
    run|focus mode||Put me in focus mode. Use the skill.
    run|invoice Anna||Same as last month, run invoice Anna.
    run|invoice Anna||Anna needs her bill, so run the invoice Anna skill.
    run|invoice Anna||Can you run the invoice Hannah skill for me?
    list|||What skills are saved on here?
    list|||Skills list, please.
    list|||I forgot what I've taught you. Which skills are there?
    list|||Run through the names of my skills for me.
    list|||Have I got any skills yet, and if so, which ones?
    list|||Benson. Skills. What have I got?
    list|||Could you put all of my saved skills up on the screen?
    rename|budget|money check|The budget skill needs a better name. Make it money check.
    rename|focus mode|library voice|Rename my focus mode skill. New name, library voice.
    rename|weekly report|board update|From today the weekly report skill is called board update.
    rename|invoice Anna|invoice Anna Schmidt|Could we switch the name of the invoice Anna skill to invoice Anna Schmidt?
    rename|standup|team catch up|Stand-up is a silly name for that skill, rename it to team catch up.
    rename|morning setup|early bird|I'd prefer if the morning setup skill was called early bird.
    rename|budget|spending plan|Rename skill budget, new name spending plan, thank you.
    delete|invoice Anna||We don't bill her any more, so you can delete the invoice Anna skill.
    delete|budget||Could you please remove my budget skill? I've moved to an app for that.
    delete|weekly report||Bin that weekly report skill, it was a one-off.
    delete|morning setup||Morning setup can go. Delete that skill.
    delete|focus mode||I never touch the focus mode skill these days. Just wipe it.
    delete|standup||Unlearn the standup skill, please.
    delete|weekly report||Delete a skill for me. The weekly report one.
    describe|standup||I can't remember what the standup skill actually does. Can you tell me?
    describe|morning setup||Walk me through what's inside the morning setup skill.
    describe|invoice Anna||Before I run it, what exactly does invoice Anna do?
    automatic_on|weekly report||From now on I'd like the weekly report skill to go off automatically.
    automatic_on|focus mode||Set focus mode to automatic, please.
    automatic_off|morning setup||The morning setup skill keeps starting by itself. Stop it running automatically.
    automatic_off|invoice Anna||No more automatic for invoice Anna, I'll ask for it when I want it.
    save|||save it as a skill
    save|tax folder||new skill called tax folder
    save|bug triage||save this as a skill named bug triage
    save|desk reset||make a skill called desk reset
    save|coffee run||turn this into a skill called coffee run
    save|lights out||save that skill as lights out
    save|playlist shuffle||make that my playlist shuffle skill
    save|||save this as a skill please Benson
    save|clean inbox||create a skill called clean inbox
    save|dinner plans||make it a skill, call it dinner plans
    save|site check||keep that as a skill named site check
    save|tweet draft||save the last thing as a skill called tweet draft
    save|||add this as a skill
    save|pull latest||save a skill called pull latest
    save|||turn the last two steps into a skill
    save|send timesheet||could you take what you just did and save it as a skill called send timesheet
    save|archive receipts||I want to be able to do this again later, so save it as a skill called archive receipts
    save|press kit||when you're done with that make it a skill and call it press kit
    save|book a room||please save the thing with the calendar and the email as a skill named book a room
    save|Thursday handover||can you save all of that as one skill and name it Thursday handover
    save|recording setup||I'd like you to make a new skill from the last few things I asked for, called recording setup
    save|sprint planning||make a skill out of the last five minutes and call it sprint planning
    save|||could we save what you just did with the spreadsheet as a skill
    save|open the shop||let's keep those three steps together as a skill called open the shop
    save|check the servers||Benson can you create a skill that does exactly that and name it check the servers
    save|goodnight||So that's basically what I do every night. Make it a skill and call it goodnight.
    save|guest list||Yeah, that's right. Okay, can you, um, save that as a skill? Call it, uh, guest list.
    save|||Oh, that's so much faster than how I do it. I'd like that saved as a skill.
    save|welcome pack||I'm going to need this for every new client, so, um, let's save it as a skill, and the name can be welcome pack.
    save|vet appointment||Good job. Now save that as a skill, and for the name just put vet appointment.
    run|standup||run my standup
    run|budget||run budget
    run|focus mode||focus mode skill please
    run|morning setup||do my morning setup
    run|weekly report||weekly report skill, Benson
    run|invoice Anna||start the invoice Anna skill
    run|morning setup||run morning set up please
    run|focus mode||do focus mode
    run|invoice Anna||run my invoice Anna skill
    run|standup||begin the standup skill
    run|weekly report||run weekly rapport
    run|morning setup||can you run my morning setup while I get a coffee
    run|budget||Benson would you please start the budget skill for me
    run|focus mode||I'm about to start writing so run focus mode
    run|invoice Anna||run the invoice Anna skill and tell me when it's finished
    run|weekly report||if you're not busy go ahead and do the weekly report skill
    run|standup||let's get going with the standup skill
    run|focus mode||could you use the focus mode skill this time
    run|morning setup||Good morning. Okay, let's do this. Run morning setup.
    run|invoice Anna||Um, what was it called, invoice Anna, yeah, run that skill.
    run|budget||The boss wants numbers. Run the budget skill for me please.
    run|standup||I think everybody's here now. Run the stand up skill.
    list|||list skills
    list|||tell me my skills
    list|||what skills have I made so far
    list|||show the skills I have
    list|||can you list all the skills I've made with you
    list|||I'd like to see every skill you have saved for me
    list|||I made a few of these last week. What are my skills called?
    rename|focus mode|quiet hours|rename focus mode to quiet hours
    rename|standup|team huddle|rename the standup skill team huddle
    rename|invoice Anna|monthly Anna bill|rename invoice Anna to monthly Anna bill
    rename|weekly report|Friday numbers|change the weekly report skill name to Friday numbers
    rename|morning setup|open the office|can you change what the morning setup skill is called to open the office
    rename|budget|spending check|please give my budget skill the name spending check
    rename|weekly report|team recap|I keep forgetting what it's called. Rename the weekly report skill to team recap.
    delete|focus mode||delete the focus mode skill
    delete|budget||remove the budget skill
    delete|weekly report||delete my weekly report skill
    delete|invoice Anna||forget invoice Anna, that skill's no use to me
    delete|morning setup||can you clear out the morning setup skill, I've changed jobs
    delete|standup||please delete the standup skill because we stopped doing those
    delete|invoice Anna||I made that one by accident. Delete the invoice Anna skill.
    describe|budget||what does the budget skill do
    describe|focus mode||what will focus mode do if I run it
    describe|weekly report||can you tell me the steps in the weekly report skill
    automatic_on|invoice Anna||run invoice Anna automatically
    automatic_on|standup||turn on automatic for the standup skill so I don't have to ask
    automatic_off|morning setup||stop doing morning setup automatically
    automatic_off|focus mode||Focus mode came on by itself again. Turn off automatic for that skill.
    save|||save this skill
    save|tidy up||make a skill named tidy up
    save|morning email||save the last three things as a skill called morning email
    save|rent check||skill from that, call it rent check
    save|||save that as a new skill
    save|reading list||make this my reading list skill
    save|upload invoices||save what we just did as a skill named upload invoices
    save|first coffee||call that skill first coffee and save it
    save|pick a song||store that as a skill called pick a song
    save|pack the car||can you make that a skill called pack the car
    save|||create a skill for what we just did
    save|hotel search||let's save that as a skill named hotel search
    save|post to LinkedIn||save these two steps as a skill called post to LinkedIn
    save|mute everything||make a new skill, name it mute everything
    save|lecture notes||turn what you just did into a skill called lecture notes
    save|payday||please save this as a skill called payday
    save|bedtime story||I want this saved as a skill called bedtime story
    save|zoom ready||add that to my skills, call it zoom ready
    save|||new skill please, save this one
    save|resize photos||I'm so tired of doing that by hand, save it as a skill called resize photos
    save|plan the sprint||we do this every Monday so make it a skill called plan the sprint
    save|thumbnail export||that came out really well, save it as a skill named thumbnail export
    save|sales snapshot||my manager asks for this all the time, so can you save it as a skill called sales snapshot
    save|wrap up||before I close everything, save what we did as a skill called wrap up
    save|||it took me ages to get that right, please keep it as a skill
    save|order contacts||thanks Benson, that's exactly what I needed, now make it a skill called order contacts
    save|pay the gas bill||I'll need that again next month so turn it into a skill called pay the gas bill
    save|class prep||Okay so, um, first we opened the calendar and then the, the notes thing, right, so all of that, save it as a skill and call it class prep.
    save|||Hmm, let me think. Yeah. I think, I think that's worth keeping, so go on, make a skill out of it.
    save|swim practice||So the thing is my daughter has practice every Thursday and I always do this, so, uh, make it a skill, call it swim practice.
    run|morning setup||please run my morning setup skill
    run|standup||run standup now
    run|weekly report||start weekly report
    run|budget||start my budget skill
    run|focus mode||switch to the focus mode skill
    run|invoice Anna||run invoice Anna again
    run|standup||use my standup skill
    run|focus mode||can you run focus mode
    run|weekly report||do the weekly report skill
    run|invoice Anna||could you run invoice Anna
    run|focus mode||start up focus mode for me
    run|morning setup||run the skill called morning setup
    run|morning setup||I just got to the office, start my morning setup
    run|standup||my meeting's in ten minutes, can you run the standup skill
    run|weekly report||it's the end of the week so run my weekly report
    run|budget||I want to see where my money went, run the budget skill
    run|invoice Anna||Anna's project wrapped up today, run the invoice Anna skill
    run|morning setup||start the morning set up skill
    run|standup||run the stand ups skill
    run|weekly report||run the wheat lee report skill
    run|budget||run the budge it skill
    run|focus mode||run focus moat
    list|||which skills have I got
    list|||display my skills
    list|||name my skills
    list|||what skills can I use
    list|||list everything under my skills
    list|||I'm showing my husband how this works, so read me the list of my skills
    list|||I can't think what I named it, so let me see all my skills
    rename|budget|cash flow|rename budget to cash flow
    rename|standup|quick sync|rename my standup skill to quick sync
    rename|morning setup|day starter|change the skill name from morning setup to day starter
    rename|budget|bills|the budget skill is now called bills
    rename|invoice Anna|invoice Anna Lopez|we have a new client with the same name, so rename invoice Anna to invoice Anna Lopez
    rename|weekly report|Monday report|it goes out on Mondays now, so rename the weekly report skill to Monday report
    rename|focus mode|do not bother me|rename the focused mode skill to do not bother me
    delete|morning setup||delete morning setup
    delete|standup||delete my standup skill
    delete|focus mode||remove the skill called focus mode
    delete|invoice Anna||get rid of my invoice Anna skill
    delete|budget||I do all that in Excel now, so delete the budget skill
    delete|weekly report||delete the weekly reports skill
    delete|standup||Um, so I was going through these and, well, the stand, sorry, the standup skill, I don't think I need it, so you can delete that.
    describe|invoice Anna||how does the invoice Anna skill work
    describe|standup||what's the standup skill for
    describe|morning setup||explain the morning set up skill to me
    automatic_on|budget||budget should run automatically
    automatic_on|morning setup||I always forget to start it, so run the morning setup skill automatically
    automatic_off|standup||switch automatic off for standup
    automatic_off|focus mode||it kept going off during calls, so stop running focus mode automatically
    """.split(separator: "\n").map(String.init)

    static let ordinary = """
    save this as budget
    save the document as weekly report final
    save this page as a PDF on my desktop
    save that image to my pictures folder
    save all the open files in Xcode
    run the tests in the terminal
    run npm install in this folder
    run a virus scan
    Benson run software update
    run the numbers in column C again
    open Safari
    open the budget spreadsheet
    open my standup notes in Notion
    open the invoice Anna sent me yesterday
    can you open downloads
    open LinkedIn and go to my skills section
    open the skills matrix in Excel
    make a new folder called taxes
    make the text bigger
    make this window full screen
    make a reminder to call the dentist at three
    make a table of employee skills in this doc
    create a new note titled groceries
    create an event for Thursday at two called standup
    create a spreadsheet with a budget for the wedding
    create a playlist with some jazz
    use dark mode
    use Chrome for this link
    use a bigger font for the heading
    start a timer for ten minutes
    start a new email to Rebecca
    start screen recording
    start a Zoom call with the design team
    show me the weather for tomorrow
    show the desktop
    show me last month's budget in Numbers
    show my calendar for next week
    delete this email
    delete the last sentence
    delete the budget tab from this spreadsheet
    delete the old weekly report from the shared drive
    delete everything in the trash
    rename this file to budget 2027
    rename the folder on my desktop to client photos
    rename sheet two to weekly report
    call mom on FaceTime
    call Anna about the invoice
    call the plumber back please
    add milk to my shopping list
    add a skills section to my resume
    add public speaking to the skills on my resume
    add a row to the budget sheet for parking
    add standup to my calendar every weekday at nine thirty
    cancel my standup meeting
    email the weekly report to Tom
    Benson what time is standup tomorrow
    move standup to eleven
    tell the team I'll be late for standup
    print the weekly report
    attach the weekly report to this message
    send Anna the invoice for December
    did Anna pay her invoice yet
    reply to Anna and say the invoice is on its way
    find the weekly report from last Tuesday
    how much is left in the budget for marketing
    change the budget for travel to four hundred dollars
    search for leadership skills
    search YouTube for knife skills for beginners
    google how to improve my listening skills
    find a course on negotiation skills
    look up the top skills employers want in 2027
    type I have strong communication skills and a passion for design
    write a paragraph about my leadership skills for the cover letter
    highlight the skills column
    copy the list of skills from this job posting
    sort the candidates by skill level
    text Dave and ask if his kid wants to join the soccer skills camp
    bold the word skills
    scroll down to the skills section on this page
    what's the best way to pick up new skills as an adult
    proofread the skills part of my application
    play some music
    pause the video
    skip this song
    turn the volume down a bit
    mute the computer
    turn up the brightness
    close this tab
    close all the windows except this one
    put Slack on the left and Chrome on the right
    minimize everything
    switch to the other desktop
    quit Photoshop
    go back
    list the files on my desktop
    take a screenshot of this window
    undo that
    copy this and paste it into Notes
    turn off automatic capitalization
    Benson what's on my calendar today
    remind me to take the bins out tonight
    set an alarm for six forty five
    what's fifteen percent of two hundred and thirty
    translate this paragraph to Spanish
    summarize this article for me
    um can you read my unread messages
    send a message to Priya saying I'm running ten minutes behind
    reply all and say thanks everyone
    archive all the newsletters from this week
    turn on do not disturb for an hour
    connect my AirPods
    turn the Wi-Fi off and on again
    lock the screen
    find the PDF I downloaded this morning
    how do I set up two factor on GitHub
    go to nytimes dot com
    book a table for four on Friday night
    order more printer ink on Amazon
    what's the battery at
    eject the USB drive
    zip these files and email them to Carla
    fix the spelling in this paragraph
    type hello there, hope you had a good weekend
    please put the weekly report in the team folder
    what did we decide in standup yesterday
    paste my standup notes into Slack
    google what focus mode does on an iPhone
    send Kim a photo of my morning setup
    what does the weekly report say about churn
    play the morning news
    save what we just wrote as weekly report
    save it to the budget folder
    save this draft and close it
    save the attachment from Luis to Dropbox
    save my resume with the updated skills section
    save this recipe to my bookmarks
    run the Python script in my projects folder
    run Disk Utility
    run a spell check on the whole document
    run a speed test
    um run git pull in this directory
    run a search for remote jobs that need Excel skills
    open Spotify
    open the weekly report in Word
    open the email from Anna with the invoice attached
    open a new tab
    open the budget meeting link
    open the skills training folder on the shared drive
    open Figma and pull up the landing page file
    make a copy of the budget spreadsheet for January
    make the window a little wider
    make a list of the skills mentioned in this job ad
    make this paragraph shorter
    make a slide about the skills gap in our industry
    make a bullet list out of this
    make Chrome my default browser
    create a document called project plan
    create a survey asking the team what skills they want to learn
    create a calendar invite for the budget review on Monday
    create a pull request for this branch
    create a new contact for Anna Fischer
    use the eraser tool
    use the external microphone
    use British spelling in this letter
    start playing my liked songs
    start a thirty second countdown
    start writing a message to Grandma
    start the next episode
    join the standup call on Google Meet
    show hidden files in Finder
    show me photos from Lisbon
    show me how much RAM I'm using
    show me candidates with Python skills in the spreadsheet
    show me the invoice from Anna again
    delete that last word
    delete all the screenshots on my desktop
    delete the standup event on Friday
    delete the skills paragraph from my cover letter
    delete row twelve
    rename this photo to beach sunset
    rename the budget file to budget old
    rename the Slack channel to weekly report discussion
    rename this playlist road trip
    call Josh
    call Anna's office and put it on speaker
    call my brother when you get a second Benson
    add a comma after however
    add Nina to the standup invite
    add JavaScript to the skills list on my LinkedIn
    add fifty dollars to the grocery budget
    add a bookmark for this site
    add two hours to the invoice for Anna
    push standup back by half an hour today
    let everyone know there's no standup tomorrow
    who's running standup this week
    forward the weekly report to my manager
    is the weekly report due today or tomorrow
    put a chart in the weekly report
    compare the budget with what we actually spent
    find the cell where the budget goes over ten thousand
    draft an email to finance about next year's budget
    message Anna that her invoice is overdue
    upload Anna's invoice to QuickBooks
    search Pinterest for morning desk setup ideas
    look up reviews of the focus mode on the new Kindle
    find a video about setting up focus mode in iOS
    search for books on people skills
    what soft skills should I mention in an interview
    is there any social skills training for kids near me
    read the skills requirements from this job description out loud
    paste my list of work skills into the application form
    type my skills include sales, planning and customer support
    change the skills heading to blue
    write a thank you note to the skills workshop organizers
    email HR about the skills training on Wednesday
    find the tab with the skills matrix
    translate the word skill into French
    how do you spell skillful
    watch that video about basketball dribbling skills
    update my skills on Indeed to include bookkeeping
    set a reminder to practice my piano skills at seven
    next track
    set the volume to forty percent
    unmute
    dim the display
    close Safari
    close the window behind this one
    move this window to my other monitor
    hide everything but Word
    force quit Teams, it's frozen
    reload the page
    scroll up a little
    click the blue button
    press enter
    turn on automatic backups in Time Machine
    cut this paragraph and put it at the top
    go to the next slide
    what's the date next Friday
    wake me up at seven
    how many ounces in a liter
    explain what this error message means
    what does this email want me to do
    write a polite reply saying no thanks
    text Sam I'm outside
    uh check if the landlord wrote back
    mark all of these as read
    unsubscribe me from this mailing list
    switch off Bluetooth
    put the computer to sleep
    restore the file I just trashed
    find my tax return from 2024
    list everyone who's in the standup channel
    what does the budget say for office rent
    compare flights to Denver for the tenth
    track my UPS package
    how much storage do I have left
    remember that my parking spot is B twelve
    convert this picture to a JPEG
    share my screen in the meeting
    make this sentence sound less angry
    Run the app on the simulator.
    Run that last command again in the terminal.
    Could you run a backup to the external drive?
    Run the budget numbers past Claire in an email.
    Run me through the weekly report Dana sent.
    Run the macro in this Excel sheet.
    Run a word count on this essay
    run brew update, please
    Run the slideshow from the beginning.
    Benson, run a quick search for skills based hiring.
    Run the installer in my downloads.
    run the build script and tell me if it fails
    Run the video at double speed.
    Run Windows in Parallels.
    Run a check for broken links on my website.
    Run the cleaning cycle on the printer, it's streaky again.
    Save my place in this article.
    Save. Then close the document.
    Save the budget as a CSV, please.
    Could you save Anna's invoice in the clients folder?
    Save the weekly report under a different name so I don't overwrite the old one.
    save this as standup notes December
    Save a copy of the skills assessment to iCloud.
    save the chat transcript to a text file
    Save this Word file as morning setup checklist.
    Save these photos to a new album, call it ski trip.
    Save that address to my contacts.
    Save this song to my library.
    Save the whole email thread as one PDF, call it legal dispute.
    Save this search.
    Save the presentation as communication skills workshop.
    Save what's on the clipboard into a file called ideas.
    Open up the weekly report, the one from the second week of November.
    Open the budget file and jump to the summary tab.
    Open Terminal, and a fresh window in Chrome.
    Open the Anna invoice, not the Hannah one.
    Open preferences.
    Open the last file I was working on.
    Open the PDF called skills for life.
    Open the page about focus mode on Apple's support site.
    Open Google Maps and find a pharmacy.
    open the folder where I keep my standup recordings
    Open the calendar, then jump to March.
    Could you open my last three downloads?
    Open Teams, would you? I've got standup in two minutes.
    Open the photo of my desk, it's called morning setup dot jpeg.
    Rename this layer background.
    Rename the budget doc, it should say household budget 2027.
    Rename all these photos with today's date.
    Rename the standup meeting in my calendar to team sync.
    Rename the weekly report document to week fifty one report.
    Rename the tab to skills and training.
    Can you rename my Mac to studio?
    Rename the invoice PDF so it starts with Anna's last name.
    rename that variable to total count
    Rename the group chat. Call it Christmas dinner.
    Delete the draft I was writing to Anna about the invoice.
    Delete the second paragraph. It's too long.
    Delete the skills column from this table, please.
    Delete my six a.m. alarm.
    Delete the budget email from Carl.
    Delete the duplicate of the weekly report, keep the newer one.
    Delete my last message to Priya.
    Delete the standup reminder, I don't need it today.
    Delete this event and tell the guests why.
    Delete every photo that's blurry.
    Delete the Zoom app, I never use it.
    Delete my browsing history from the past hour.
    Delete the word skilled and put experienced instead.
    Is Anna's invoice the one for nine hundred or twelve hundred?
    Benson, did the weekly report go out already?
    I'm going to miss standup. Let Marcus know.
    Put twenty minutes for budget review on my calendar tomorrow.
    How far over budget are we on the kitchen?
    Ask Anna if she got the invoice.
    Could you dig out the weekly report from before Thanksgiving?
    Remind me to stand up every hour.
    Look for the invoice number in Anna's last email.
    Is there a focus mode in Microsoft Word?
    Type, the budget is attached, let me know if you have questions.
    Share the budget with Olivia, view only.
    Start taking notes, standup's about to begin.
    What was the total on the budget Sarah shared?
    Find a good morning setup for small desks on YouTube.
    My weekly report is open in Pages. Add a heading that says risks.
    Swap standup and lunch on my calendar for Wednesday.
    How would you rate my writing skills based on this essay?
    I need a better word for skills in this sentence.
    Who on my LinkedIn has data science skills?
    Move skills above education on my resume.
    Write a job post for someone with strong spreadsheet skills.
    Put together a quiz that tests kids' math skills.
    Count how many times the word skill shows up on this page.
    What are my weakest skills according to this performance review?
    Read me the article about the trade skills shortage.
    My cooking skills are terrible. Find me an easy pasta recipe.
    Create a folder called skills workshop handouts.
    Replace skills with abilities everywhere in this document.
    Sign me up for the presentation skills webinar.
    Download the skills framework from the government site.
    Make a chart of skill scores by department.
    Add a column for skills next to the names.
    Print two copies of the life skills worksheet.
    Louder.
    Can you have Mail check for new messages automatically every minute?
    Hang on, go back to the last tab.
    Is it going to rain? I'm thinking of biking.
    Hey, um, what was that restaurant I looked up yesterday?
    Paste it here, but without the formatting.
    Let's call it a day. Shut down the Mac.
    Call this number and ask if they're open Sunday.
    Call my dentist, then remind me to pay the bill.
    Use the big screen for the video and the laptop for my notes.
    Make it quieter, someone's sleeping.
    Make me a packing list for three days in Chicago.
    Create a zip of this folder and drop it in the shared drive.
    Show me who's free at four.
    Start a new paragraph here.
    Add this to my reading list.
    Add a slide after this one. Title it next steps.
    Open the budget spreadsheet again. I need to check the rent line.
    Find the weekly report and send it to Elena.
    Standup moved to ten, so update my calendar.
    I've got the budget open. Add a row for insurance.
    Anna still hasn't paid. Find the invoice and send it to her again.
    Go to the weekly report folder and sort it by date.
    Standup ran long. Push my next meeting back fifteen minutes.
    Open my email and see if the weekly report came in.
    The budget is wrong. Change the January total to three thousand.
    Pull up Anna's invoice and read me the due date.
    I'm late for standup, so text Omar and tell him to start without me.
    Download the weekly report, then put it on my desktop.
    Print the budget, and, um, make it double sided.
    Find the photo of my morning setup and post it to Instagram.
    Notion has a focus mode, right? Show me where the button is.
    Take the budget spreadsheet and turn it into a pie chart.
    Look at the weekly report and tell me which region did worst.
    Somebody's in the standup room. Book a different one.
    Play the recording of yesterday's standup and skip the first five minutes.
    Anna sent two invoices. Open the second one.
    Email Anna, and attach the invoice from my downloads.
    The weekly report has a typo on page two. Fix it for me.
    Close the budget and don't save the changes.
    Copy the totals from the budget and paste them into the email to Raj.
    I finished the weekly report. Mark it as done in my to do list.
    There's a stand-up comedy show on Friday. Get me two tickets.
    Put the weekly report on the left and my notes on the right.
    Check the standup channel and tell me if anyone's off sick.
    The article is called my morning setup. Save it for later.
    Write to Anna that the invoice was wrong and we'll send a new one.
    Make a folder called budget and move these three files into it.
    Rename the file to weekly report, then close Finder.
    Duplicate last week's weekly report and clear the numbers.
    Our budget meeting got cancelled. Take it off my calendar.
    Search my mail for budget and open the newest one.
    Standup is at nine tomorrow. Set an alarm for eight thirty.
    Someone shared a budget template with me. Can you open it?
    Read the focus mode chapter and give me the main points.
    Delete the invoice to Anna from the drafts folder, then start a blank one.
    Look up Anna's address, I need it for the invoice.
    Let's finish the budget later. Open my email for now.
    look up the skills needed to be a nurse
    add teamwork to my skills on the CV
    what skills does this job ask for
    find a skills coach near Boston
    text my sister that her driving skills are improving
    I'm updating my resume. Put the skills section in two columns.
    open the skills and hobbies page on my website
    write three interview questions about problem solving skills
    show me videos on drawing skills
    summarize the chapter about social skills
    the skills test is on Monday, put it in my calendar
    make the skills list on this slide alphabetical
    save the job ad that mentions negotiation skills
    search for skill based matchmaking in Halo
    delete the skills tab from my portfolio site
    open Slack
    open my email
    open the trash
    open YouTube in a private window
    open system settings
    open the last tab I closed
    run the unit tests
    run this script
    run the updates tonight after I've gone to bed
    run the calculator
    run a diagnostic on my Wi-Fi
    save this file
    save the changes
    save this video for later
    save as draft
    save the spreadsheet to my USB stick
    save this as final version two
    rename this folder old projects
    rename the recording to guitar take four
    rename the document meeting agenda
    delete this photo
    delete the last line
    delete the voicemail from the bank
    delete the empty rows in this sheet
    make a new spreadsheet
    make this bold
    make the font smaller
    create a group called family
    create a new branch called fix login
    create a poll for Saturday's game
    use my work email for this
    use metric units
    start the music
    start a stopwatch
    start dictation
    show my downloads
    show me the news
    show me flights to Rome in May
    call dad
    call the front desk
    add eggs and butter to the list
    add a photo to this slide
    add Chloe to the call
    turn off the lights in the office
    turn up the music
    set a timer for the pasta, nine minutes
    what time is it in Tokyo
    how tall is Mount Everest
    who won the game last night
    send this to Ben
    play the new Taylor Swift album
    find cheap hotels in Porto
    read that last message again
    switch to Chrome
    scroll to the comments
    zoom in
    highlight this sentence
    undo the last three changes
    write back and tell him yes
    remind me at noon to call the school
    look for a blue jacket under a hundred dollars
    what did I copy a minute ago
    So I was thinking, maybe we could, um, move the dentist to next week. Can you email them?
    I can't hear a thing. Turn it up.
    run Photoshop
    run the budget macro in Excel
    run the setup file I just downloaded
    run the sales query in the database
    run cargo build in the terminal
    run a malware scan on that download
    run the standup slides in presenter mode
    run this through Google Translate
    run an ad on Instagram for the bake sale
    run the disk cleanup tool
    run the server on port eight thousand
    run the linter on this project
    run the resize shortcut in the Shortcuts app
    run a grammar check on the weekly report before I send it
    run the trailer again from the start
    run two copies of this through the printer
    save the budget and close Excel
    save this invoice as Anna December
    save the email from the school as a PDF
    save this map for offline
    save the recording as standup Tuesday
    save my work
    save this playlist to my account
    save the table as an image
    save this contact as Anna from accounting
    save the weekly report to the finance folder
    save this page to read on the train
    save a screenshot of the budget chart
    save the new logo over the old one
    save the certificate from my Udemy skill course
    save this reply as a template
    save everything in this window before I restart
    open Calculator
    open the budget in Google Sheets
    open the weekly report draft from Monday
    open the standup agenda
    open my Udemy course on Excel skills
    open Anna's invoice in Preview
    open the link Jen sent me
    open the camera
    open a blank document
    open the folder called morning setup photos
    open Instagram and check my messages
    open the second result
    open the focus settings on my Mac
    open Messages and find the one from the plumber
    open the menu from that Thai place
    open both of those PDFs side by side
    start a new document
    start the budget meeting on Zoom
    start a group call with Mia and Leo
    start the presentation
    start a new weekly report in Word from the blank template
    start downloading the movie
    start a countdown for the eggs, seven minutes
    start the backup now
    start a reply to Anna about her invoice
    start a new chat with support
    start the podcast where I left off
    start recording the standup call
    start the next lesson in my Udemy skill course
    start Xcode
    delete this comment
    delete the old budget spreadsheet
    delete the standup notes from last month
    delete Anna's invoice from my downloads
    delete the first slide
    delete that calendar event
    delete the extra weekly report in my downloads
    delete all the spam
    delete the app I installed yesterday
    delete the soft skills line from my resume
    delete this song from the playlist
    delete my note about the garage
    delete the reminder about the car
    delete column F
    rename this PDF to lease agreement
    rename the spreadsheet to budget draft
    rename the screenshot login error
    rename the note to standup ideas
    rename this folder weekly report archive
    rename the branch to dark mode fix
    rename the invoice file Anna January
    rename chapter three to the long road
    rename my external drive to backup
    rename the album to summer in Greece
    rename this column to amount due
    rename my resume file to skills based resume
    put three soft skills at the top of my resume
    find me a Udemy course on public speaking skills
    how long is the skill course I bought on Udemy
    what's the difference between hard skills and soft skills
    my resume needs better soft skills, suggest a few
    email the recruiter a list of my technical skills
    play the TED talk about listening skills
    translate the skills section into German
    Sofia has great people skills, write her a recommendation
    how do I upgrade my character's skills in Skyrim
    book the first aid skills class for Saturday
    check the spelling in my skills summary
    I've got an interview tomorrow, quiz me on my SQL skills
    what does skill issue mean
    the budget meeting is at four, remind me ten minutes before
    standup got cancelled, so tell me what else is on today
    how many pages is the weekly report
    share the invoice with Anna on Dropbox
    put a link to the budget in the team chat
    I'm in the middle of standup, can you mute my notifications
    ask Lena to look over the weekly report
    read me that blog post about the perfect morning setup
    does Spotify have a focus mode
    text Anna happy birthday
    play something relaxing
    turn on subtitles
    what's the weather in Boston this weekend
    close the calculator
    make the sidebar narrower
    paste that at the bottom of the page
    how do you say thank you in Japanese
    call my sister on speaker
    """.split(separator: "\n").map(String.init)
}
