# Pull List

This is my personal experiment in the future - and present - of AI driven development. As fall of 2026 wore on, I found myself increasingly unable to simply keep track of everything I was working on. Gone were the days of being heads down on a single feature for a day or two, or having maybe 5 things in flight during a busy week. **"I need a damn spreadsheet"** I told one of my friends. And then I asked "what if it wasn't just a spreadsheet."

Pull List has grown from a basic list of GitHub Pull Requests with a series of status indicators into **the primary custom tool I use to manage agent-driven development in my daily work**. It's a MacOS App (with companion web-ui) centered on the current work, and driving user attention exactly where it needs to be. Agents are given exactly the context they need to accomplish the next task, whether it's drafting a design document or fixing a merge conflict, and the app manages both state and when an agent needs input from a human. 

This has taken my daily workflow from an endless list of AI conversations with a paragraph to read each time I click one - and hope _I've_ remembered all _my_ context - to **pointed, direct questions that drive the work forward**. Modern AI knows how to ask the questions that matter, and Pull List takes advantage of that.

You probably don't want to just use Pull List as it is. Part of the beauty is that it's tuned to my workflow. What you may want to consider is how you want to apply your time where it matters. And maybe this codebase will get you started.

<figure align="center">
  <img width="1331" height="1159" alt="Screenshot 2026-12-29 at 2 05 30 PM" src="https://github.com/user-attachments/assets/673acaec-ca94-493c-bd5a-c8a134fb9629" />
  <figcaption><em>Pull List developing Pull List, December 2026</em></figcaption>
</figure>

[Usage guide](docs/usage.md) · [Testing from a Codespace](docs/usage.md#testing-from-a-codespace)

## Web access

After [pairing a device](docs/usage.md#web-access), open **Settings › Codespaces** on the Mac and edit the agent group for your repository. **Never fall back to this Mac** is off by default. Turn it on to type instructions for agents set to run in that Codespace. If the Codespace can read the primary repository but can't push to it, write jobs fail and name the repository instead of running on the Mac.

**Ask Autofix** needs Autofix in the Codespace. **Next Round** checks the agent that will receive your reply. **Autofix Notes** needs both Autofix and Fixhelp there because either can use the notes. If you allow Mac fallback later, saved notes can run on the Mac.
